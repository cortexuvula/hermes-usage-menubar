#!/usr/bin/python3
# omarchy:summary=Print the Hermes Agent usage record as JSON
# omarchy:args=[--force] [--limits-only] [--write] [--checkpoint-db PATH]
# omarchy:hidden=true
"""Collect Hermes Agent usage into one display-ready JSON record.

Hermes Agent (https://github.com/NousResearch/hermes-agent) keeps its session
history in a local SQLite store: session totals in `sessions`, per-model token
and cost counters in `session_model_usage`, and turn counts in `messages`.
This script reads that store and renders it in the record shape the Hermes
Usage panel understands, with today's tokens, the last week's bars, and the
all-time per-model and per-provider breakdown.

Everything is local. No provider endpoint is called, nothing is uploaded, and
no network access is required.

Usage:

    hermes-usage.py                           # print the record on stdout
    hermes-usage.py --write                   # write it into the agents usage directory
    hermes-usage.py --limits-only             # skip SQLite scanning; emit quota snapshots only
    hermes-usage.py --checkpoint-db <path>    # maintain local delta checkpoints for multi-day accuracy

`--force` is accepted and ignored so this script can be dropped into
`omarchy-agent-usage-<agent>` slots unchanged; `--limits-only` skips local SQLite
store scanning and emits a minimal quota-only record with fresh sanitized
observations from an explicitly invoked companion. Local refresh never fetches
account quotas over the network.

Exit codes: 0 with a record printed/written, 1 with no usable input or a refused
write. Quota-only records contain no fabricated local activity.
"""

from __future__ import annotations

import argparse
import bisect
import datetime as dt
import importlib.util
import io
import json
import math
import os
import sqlite3
import stat
import sys
from fractions import Fraction
from pathlib import Path
from typing import Any, Iterable, Optional

# Explicit absolute local import: works with system Python -I; no Hermes APIs.
_quota_spec = importlib.util.spec_from_file_location(
    "hermes_usage_quota_io",
    Path(__file__).resolve().parents[1] / "hermes-usage-export" / "quota_io.py",
)
quota_io = importlib.util.module_from_spec(_quota_spec)
_quota_spec.loader.exec_module(quota_io)

AGENT_ID = "hermes"
AGENT_NAME = "Hermes Agent"
WEEK_DAYS = 7
# Only rows touched inside this window get message-day attribution. Other
# rows use their recorded first/last span. Both are estimates, not billing days.
DAY_MAP_HORIZON_DAYS = 120
MIN_VALID_DAY = dt.date(1970, 1, 1)
HERO_LABEL = "Usage breakdown"

PROVIDER_LABELS = {
    "openai-codex": "Codex",
    "anthropic": "Anthropic",
    "nous": "Nous",
    "deepseek": "DeepSeek",
    "zai": "Zhipu",
    "meta-ai": "Meta",
    "xai": "xAI",
    "openrouter": "OpenRouter",
}

# Hardening budgets. Every query below is LIMITed, every unbounded collection
# is capped, and the serialized record has a ceiling; see each use site.
MAX_STORES = 32
MAX_PROFILE_ENTRIES = 128
MAX_PROFILE_SCAN_ENTRIES = 4096      # raw scandir DoS guard before sorting real profile dirs
MAX_DAY_GROUPS = 20000
MAX_USAGE_ROWS = 500_000             # streaming safety cap for usage rows per store
MAX_SESSION_IDS = 20000              # session ids held for prompt/message attribution
MAX_MODELS = 64                      # distinct models/providers kept
MAX_TASKS = 32                       # distinct task buckets kept
MAX_TRACKED_BUCKETS = 4096           # DoS cap before deterministic top-N folding
MAX_WARNINGS = 32                    # max typed warning codes emitted in details.warnings
MAX_MODEL_NAME_LEN = 128             # model label characters kept
MAX_TOKEN_VALUE = 2**53              # per-row counter ceiling (exact in float64/JSON)
MAX_AGGREGATE_VALUE = (1 << 63) - 1  # shared aggregate ceiling (Swift 64-bit Int.max)
SHARE_SCALE = 1_000_000              # bounded fixed-point precision (10^-6 token) for daily shares
FUTURE_SKEW_TOLERANCE_SECONDS = 300.0  # clamp slight positive clock skew (<= 5 min) to anchor_now
MAX_ACTIVE_DATES = 365               # dates kept in activeDates
MAX_RECORD_BYTES = 262144            # 256 KiB serialized payload ceiling
SQLITE_OP_BUDGET = 5_000_000         # SQLite VM ops per connection before abort
SQLITE_BUSY_TIMEOUT_MS = 2000        # don't wedge the shell on a locked live store
CHECKPOINT_BUSY_TIMEOUT_MS = 2000    # lock wait ceiling for optional local delta checkpoint DB
CHECKPOINT_RETENTION_DAYS = 35       # retain ~35 days of per-day deltas to bound checkpoint DB size
MAX_STDERR_BYTES = 8192              # max UTF-8 bytes a single run may send to stderr

TOKEN_COMPONENT_KEYS = (
    "inputTokens",
    "outputTokens",
    "cacheReadInputTokens",
    "cacheCreationInputTokens",
)
MODEL_BUCKET_KEYS = TOKEN_COMPONENT_KEYS + ("reasoningTokens",)
CORE_TOKEN_KEYS = ("inputTokens", "outputTokens")
LEGACY_SESSION_TOKEN_COLS = frozenset(
    {
        "input_tokens",
        "output_tokens",
        "cache_read_tokens",
        "cache_write_tokens",
        "reasoning_tokens",
    }
)


class CappedStderr(io.TextIOBase):
    """Write-through stderr that stops after MAX_STDERR_BYTES UTF-8 bytes."""

    def __init__(self, inner, limit: int) -> None:
        self._inner = inner
        self._limit = limit
        self._written = 0

    def write(self, text: str) -> int:
        if self._written < self._limit:
            room = self._limit - self._written
            chunk = text[:room].encode("utf-8", "replace")[:room].decode("utf-8", "ignore")
            self._written += len(chunk.encode("utf-8"))
            try:
                self._inner.write(chunk)
            except (OSError, ValueError):
                pass
        return len(text)

    def flush(self) -> None:
        try:
            self._inner.flush()
        except (OSError, ValueError):
            pass


def expand(value: str) -> Path:
    """Anchor relative paths against CWD without collapsing '..' before symlink traversal."""
    raw = os.path.expandvars(os.path.expanduser(value))
    if not os.path.isabs(raw):
        raw = os.path.join(os.getcwd(), raw)
    return Path(raw)


def hermes_home() -> Path:
    return expand(os.environ.get("HERMES_HOME") or "~/.hermes")


def state_home() -> Path:
    return expand(os.environ.get("XDG_STATE_HOME") or "~/.local/state")


def usage_dir() -> Path:
    return state_home() / "omarchy" / "agents" / "usage"


def store_paths(acc: Accumulator | None = None) -> list[Path]:
    """Every Hermes session store on this machine, primary profile first.

    Applies MAX_PROFILE_ENTRIES to profile directory inspection independently
    from MAX_STORES (which counts only accepted regular database files),
    preserves OS symlink traversal for '..' components, and deduplicates
    accepted files by (st_dev, st_ino).
    """
    home = hermes_home()
    candidates: list[Path] = [home / "state.db"]
    profiles = home / "profiles"
    profiles_is_dir = False
    try:
        profiles_st = os.stat(profiles)
        profiles_is_dir = stat.S_ISDIR(profiles_st.st_mode)
    except (FileNotFoundError, NotADirectoryError):
        profiles_is_dir = False
    except OSError:
        if acc is not None:
            acc.truncated = True
            acc.add_warning("store_unreadable")
    if profiles_is_dir:
        try:
            inspected: list[tuple[str, str]] = []
            scan_capped = False
            with os.scandir(profiles) as entries:
                for raw_count, entry in enumerate(entries):
                    if raw_count >= MAX_PROFILE_SCAN_ENTRIES:
                        scan_capped = True
                        break
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            inspected.append((entry.name, entry.path))
                    except OSError:
                        if acc is not None:
                            acc.truncated = True
                            acc.add_warning("store_unreadable")
            inspected.sort(key=lambda item: item[0])
            if len(inspected) > MAX_PROFILE_ENTRIES or scan_capped:
                if acc is not None:
                    acc.truncated = True
                    acc.add_warning("store_unreadable")
                inspected = inspected[:MAX_PROFILE_ENTRIES]
            for _, entry_path in inspected:
                candidates.append(Path(entry_path) / "state.db")
        except OSError:
            if acc is not None:
                acc.truncated = True
                acc.add_warning("store_unreadable")

    found: list[Path] = []
    seen_inodes: set[tuple[int, int]] = set()
    for path in candidates:
        try:
            st = os.stat(path)
        except (FileNotFoundError, NotADirectoryError):
            continue
        except OSError:
            if acc is not None:
                acc.truncated = True
                acc.add_warning("store_unreadable")
            continue
        if not stat.S_ISREG(st.st_mode):
            continue
        inode_key = (st.st_dev, st.st_ino)
        if inode_key in seen_inodes:
            continue
        if len(found) >= MAX_STORES:
            if acc is not None:
                acc.truncated = True
                acc.add_warning("store_unreadable")
            break
        seen_inodes.add(inode_key)
        found.append(Path(os.path.realpath(path)))
    return found


def connect(path: Path) -> sqlite3.Connection:
    """Strictly non-creating read-only connection with explicit transaction control."""
    real_path = Path(os.path.realpath(path))
    if not real_path.is_file():
        raise OSError(f"session store not found: {real_path}")
    uri = real_path.as_uri()
    try:
        conn = sqlite3.connect(
            uri + "?mode=ro",
            uri=True,
            timeout=5,
            isolation_level=None,
        )
    except sqlite3.Error:
        if not real_path.is_file():
            raise OSError(f"session store disappeared before open: {real_path}")
        conn = sqlite3.connect(
            uri + "?mode=rw",
            uri=True,
            timeout=5,
            isolation_level=None,
        )
    try:
        conn.execute("PRAGMA query_only = ON")
        conn.execute(f"PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS}")
        ops = {"n": 0}

        def _budget() -> int:
            ops["n"] += 10000
            return 1 if ops["n"] > SQLITE_OP_BUDGET else 0

        conn.set_progress_handler(_budget, 10000)
        conn.row_factory = sqlite3.Row
    except Exception:
        conn.close()
        raise
    return conn


_CHECKPOINT_BASELINES_DDL = (
    "CREATE TABLE IF NOT EXISTS row_baselines ("
    "store_key TEXT NOT NULL, "
    "session_id TEXT NOT NULL, "
    "model TEXT NOT NULL, "
    "task TEXT NOT NULL, "
    "input_tokens INTEGER, "
    "output_tokens INTEGER, "
    "cache_read_tokens INTEGER, "
    "cache_write_tokens INTEGER, "
    "reasoning_tokens INTEGER, "
    "total_tokens INTEGER NOT NULL, "
    "calls INTEGER, "
    "estimated_cost_usd REAL, "
    "actual_cost_usd REAL, "
    "updated_at REAL NOT NULL, "
    "PRIMARY KEY (store_key, session_id, model, task)"
    ")"
)

_CHECKPOINT_DELTAS_DDL = (
    "CREATE TABLE IF NOT EXISTS daily_deltas ("
    "store_key TEXT NOT NULL, "
    "session_id TEXT NOT NULL, "
    "model TEXT NOT NULL, "
    "task TEXT NOT NULL, "
    "day TEXT NOT NULL, "
    "total_tokens INTEGER NOT NULL, "
    "input_tokens INTEGER NOT NULL, "
    "output_tokens INTEGER NOT NULL, "
    "cache_read_tokens INTEGER NOT NULL, "
    "cache_write_tokens INTEGER NOT NULL, "
    "reasoning_tokens INTEGER NOT NULL, "
    "calls INTEGER NOT NULL, "
    "estimated_cost_usd REAL NOT NULL, "
    "actual_cost_usd REAL NOT NULL, "
    "last_observed_at REAL NOT NULL, "
    "PRIMARY KEY (store_key, session_id, model, task, day)"
    ")"
)

_CHECKPOINT_DELTAS_IDX_DDL = (
    "CREATE INDEX IF NOT EXISTS idx_daily_deltas_day ON daily_deltas(day)"
)

CheckpointBaseline = tuple[
    Optional[int],
    Optional[int],
    Optional[int],
    Optional[int],
    Optional[int],
    int,
    Optional[int],
    Optional[float],
    Optional[float],
]


class CheckpointStore:
    """Private, fail-safe local SQLite store for cumulative counter baselines
    and per-day observed deltas (--checkpoint-db). Never aborts collection."""

    def __init__(self, conn: sqlite3.Connection) -> None:
        self._conn: sqlite3.Connection | None = conn
        self._disabled = False
        self._pruned = False

    @property
    def disabled(self) -> bool:
        return self._disabled or self._conn is None

    @classmethod
    def open(cls, raw_path: Path | str) -> CheckpointStore | None:
        try:
            fs_path = os.fspath(raw_path)
            if isinstance(fs_path, bytes):
                if b"\x00" in fs_path:
                    raise OSError("unsafe checkpoint path")
                fs_path = os.fsdecode(fs_path)
            if not isinstance(fs_path, str) or not fs_path or "\x00" in fs_path:
                raise OSError("unsafe checkpoint path")
            target = expand(fs_path)
            parent = target.parent
            name = target.name
            if not name or "\x00" in name or "/" in name or name in (".", ".."):
                raise OSError("unsafe checkpoint filename")

            euid = os.geteuid()
            with quota_io.directory(parent, create=True) as (dfd, verify):
                for sidecar in (name + "-wal", name + "-shm", name + "-journal"):
                    try:
                        st_side = os.stat(sidecar, dir_fd=dfd, follow_symlinks=False)
                    except FileNotFoundError:
                        continue
                    if (
                        not stat.S_ISREG(st_side.st_mode)
                        or st_side.st_uid != euid
                        or (st_side.st_mode & 0o022)
                    ):
                        raise OSError(f"unsafe checkpoint sidecar: {sidecar}")

                fd = os.open(
                    name,
                    os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC,
                    0o600,
                    dir_fd=dfd,
                )
                try:
                    st = os.fstat(fd)
                    if (
                        not stat.S_ISREG(st.st_mode)
                        or st.st_uid != euid
                        or (st.st_mode & 0o022)
                    ):
                        raise OSError("unsafe checkpoint db file")
                    if (st.st_mode & 0o777) != 0o600:
                        os.fchmod(fd, 0o600)
                    file_id = (st.st_dev, st.st_ino)
                finally:
                    os.close(fd)
                verify()

                conn = sqlite3.connect(
                    str(parent / name),
                    timeout=CHECKPOINT_BUSY_TIMEOUT_MS / 1000.0,
                    isolation_level=None,
                )
                try:
                    verify()
                    st_after = os.stat(name, dir_fd=dfd, follow_symlinks=False)
                    if (st_after.st_dev, st_after.st_ino) != file_id:
                        raise OSError("checkpoint db changed during open")

                    conn.execute(f"PRAGMA busy_timeout = {CHECKPOINT_BUSY_TIMEOUT_MS}")
                    conn.execute("PRAGMA journal_mode = WAL")
                    conn.execute("PRAGMA synchronous = NORMAL")
                    conn.execute("BEGIN IMMEDIATE")
                    try:
                        conn.execute(_CHECKPOINT_BASELINES_DDL)
                        conn.execute(_CHECKPOINT_DELTAS_DDL)
                        conn.execute(_CHECKPOINT_DELTAS_IDX_DDL)
                        conn.execute("COMMIT")
                    except BaseException:
                        if conn.in_transaction:
                            conn.execute("ROLLBACK")
                        raise

                    for sidecar in (name + "-wal", name + "-shm"):
                        try:
                            sfd = os.open(
                                sidecar,
                                os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC,
                                dir_fd=dfd,
                            )
                        except OSError:
                            continue
                        try:
                            sst = os.fstat(sfd)
                            if (
                                stat.S_ISREG(sst.st_mode)
                                and sst.st_uid == euid
                                and (sst.st_mode & 0o777) != 0o600
                            ):
                                os.fchmod(sfd, 0o600)
                        except OSError:
                            pass
                        finally:
                            os.close(sfd)
                except BaseException:
                    conn.close()
                    raise
            return cls(conn)
        except (OSError, ValueError, sqlite3.Error) as error:
            print(
                f"hermes-usage: checkpoint db unavailable ({error}); continuing read-only",
                file=sys.stderr,
            )
            return None

    def disable(self, reason: str) -> None:
        if not self._disabled:
            print(
                f"hermes-usage: checkpoint db disabled ({reason}); continuing read-only",
                file=sys.stderr,
            )
            self._disabled = True
        self.close()

    def load_store(
        self, store_key: str, max_valid_day: dt.date
    ) -> tuple[
        dict[tuple[str, str, str], CheckpointBaseline],
        dict[tuple[str, str, str], dict[dt.date, int]],
    ] | None:
        if self.disabled or self._conn is None:
            return None
        baselines: dict[tuple[str, str, str], CheckpointBaseline] = {}
        deltas: dict[tuple[str, str, str], dict[dt.date, int]] = {}
        try:
            cur = self._conn.cursor()
            cur.execute(
                "SELECT session_id, model, task, input_tokens, output_tokens,"
                " cache_read_tokens, cache_write_tokens, reasoning_tokens,"
                " total_tokens, calls, estimated_cost_usd, actual_cost_usd"
                " FROM row_baselines WHERE store_key = ?",
                (store_key,),
            )
            for row in cur:
                baselines[(str(row[0]), str(row[1]), str(row[2]))] = (
                    row[3],
                    row[4],
                    row[5],
                    row[6],
                    row[7],
                    int(row[8] or 0),
                    row[9],
                    row[10],
                    row[11],
                )
            cur.execute(
                "SELECT session_id, model, task, day, total_tokens"
                " FROM daily_deltas WHERE store_key = ?",
                (store_key,),
            )
            for row in cur:
                day_obj = parse_iso_day(row[3])
                if day_obj is None or not is_valid_calendar_day(day_obj, max_valid_day):
                    continue
                tok = row[4]
                if isinstance(tok, int) and not isinstance(tok, bool) and tok > 0:
                    key = (str(row[0]), str(row[1]), str(row[2]))
                    day_map = deltas.get(key)
                    if day_map is None:
                        day_map = {}
                        deltas[key] = day_map
                    day_map[day_obj] = tok
            cur.close()
            return baselines, deltas
        except sqlite3.Error as error:
            self.disable(f"read failed: {error}")
            return None

    def commit_updates(
        self,
        baseline_upserts: list[tuple[Any, ...]],
        delta_upserts: list[tuple[Any, ...]],
        delta_deletes: list[tuple[str, str, str, str]],
        prune_before_day: str,
    ) -> bool:
        if self.disabled or self._conn is None:
            return False
        if not baseline_upserts and not delta_upserts and not delta_deletes:
            if self._pruned:
                return True
            try:
                has_expired = self._conn.execute(
                    "SELECT 1 FROM daily_deltas WHERE day < ? LIMIT 1",
                    (prune_before_day,),
                ).fetchone()
            except sqlite3.Error as error:
                self.disable(f"prune check failed: {error}")
                return False
            if has_expired is None:
                self._pruned = True
                return True
        try:
            self._conn.execute("BEGIN IMMEDIATE")
            try:
                if delta_deletes:
                    self._conn.executemany(
                        "DELETE FROM daily_deltas"
                        " WHERE store_key = ? AND session_id = ? AND model = ? AND task = ?",
                        delta_deletes,
                    )
                if baseline_upserts:
                    self._conn.executemany(
                        "INSERT INTO row_baselines ("
                        "store_key, session_id, model, task,"
                        " input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,"
                        " reasoning_tokens, total_tokens, calls,"
                        " estimated_cost_usd, actual_cost_usd, updated_at"
                        ") VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)"
                        " ON CONFLICT(store_key, session_id, model, task) DO UPDATE SET"
                        " input_tokens = excluded.input_tokens,"
                        " output_tokens = excluded.output_tokens,"
                        " cache_read_tokens = excluded.cache_read_tokens,"
                        " cache_write_tokens = excluded.cache_write_tokens,"
                        " reasoning_tokens = excluded.reasoning_tokens,"
                        " total_tokens = excluded.total_tokens,"
                        " calls = excluded.calls,"
                        " estimated_cost_usd = excluded.estimated_cost_usd,"
                        " actual_cost_usd = excluded.actual_cost_usd,"
                        " updated_at = excluded.updated_at",
                        baseline_upserts,
                    )
                if delta_upserts:
                    self._conn.executemany(
                        "INSERT INTO daily_deltas ("
                        "store_key, session_id, model, task, day,"
                        " total_tokens, input_tokens, output_tokens, cache_read_tokens,"
                        " cache_write_tokens, reasoning_tokens, calls,"
                        " estimated_cost_usd, actual_cost_usd, last_observed_at"
                        ") VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"
                        " ON CONFLICT(store_key, session_id, model, task, day) DO UPDATE SET"
                        " total_tokens = daily_deltas.total_tokens + excluded.total_tokens,"
                        " input_tokens = daily_deltas.input_tokens + excluded.input_tokens,"
                        " output_tokens = daily_deltas.output_tokens + excluded.output_tokens,"
                        " cache_read_tokens = daily_deltas.cache_read_tokens + excluded.cache_read_tokens,"
                        " cache_write_tokens = daily_deltas.cache_write_tokens + excluded.cache_write_tokens,"
                        " reasoning_tokens = daily_deltas.reasoning_tokens + excluded.reasoning_tokens,"
                        " calls = daily_deltas.calls + excluded.calls,"
                        " estimated_cost_usd = daily_deltas.estimated_cost_usd + excluded.estimated_cost_usd,"
                        " actual_cost_usd = daily_deltas.actual_cost_usd + excluded.actual_cost_usd,"
                        " last_observed_at = CASE"
                        " WHEN excluded.last_observed_at > daily_deltas.last_observed_at"
                        " THEN excluded.last_observed_at"
                        " ELSE daily_deltas.last_observed_at END",
                        delta_upserts,
                    )
                if not self._pruned:
                    self._conn.execute(
                        "DELETE FROM daily_deltas WHERE day < ?",
                        (prune_before_day,),
                    )
                    self._pruned = True
                self._conn.execute("COMMIT")
            except BaseException:
                if self._conn.in_transaction:
                    self._conn.execute("ROLLBACK")
                raise
            return True
        except sqlite3.Error as error:
            self.disable(f"commit failed: {error}")
            return False

    def close(self) -> None:
        if self._conn is not None:
            try:
                self._conn.close()
            except sqlite3.Error:
                pass
            self._conn = None


def columns(conn: sqlite3.Connection, table: str) -> set[str]:
    return {str(row["name"]) for row in conn.execute(f"PRAGMA table_info({table})")}


def has_table(conn: sqlite3.Connection, table: str) -> bool:
    row = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", (table,)
    ).fetchone()
    return row is not None


def day_string(value: dt.date) -> str:
    return value.isoformat()


def parse_iso_day(value: Any) -> dt.date | None:
    """Strictly parse a YYYY-MM-DD calendar date; reject malformed or negative years."""
    if not isinstance(value, str) or len(value) != 10 or value[4] != "-" or value[7] != "-":
        return None
    try:
        return dt.date.fromisoformat(value)
    except ValueError:
        return None


def is_valid_calendar_day(day: dt.date, max_valid_day: dt.date) -> bool:
    """Consistent with clean_epoch: reject pre-1970 and future calendar dates beyond max_valid_day."""
    return MIN_VALID_DAY <= day <= max_valid_day


def recent_dates(days: int = WEEK_DAYS, today: dt.date | None = None) -> list[str]:
    anchor = today if today is not None else dt.date.today()
    return [day_string(anchor - dt.timedelta(days=offset)) for offset in range(days - 1, -1, -1)]


def day_start_epoch(day: dt.date) -> float:
    return dt.datetime.combine(day, dt.time.min).timestamp()


def empty_bucket() -> dict[str, int | None]:
    return {
        "inputTokens": None,
        "outputTokens": None,
        "cacheReadInputTokens": None,
        "cacheCreationInputTokens": None,
        "reasoningTokens": None,
    }


def _record_sqlite_error(
    acc: Accumulator | None, error: sqlite3.Error, context: str
) -> None:
    """Log an internal SQLite failure cleanly and record the typed warning code."""
    code = "sqlite_budget_exceeded" if "interrupted" in str(error).lower() else "sqlite_error"
    if acc is not None:
        acc.truncated = True
        acc.add_warning(code)
    print(f"hermes-usage: {context}: {error}", file=sys.stderr)


def clamp_token(value: Any, acc: Accumulator | None = None) -> int | None:
    """Validate a single-row non-negative integer counter up to MAX_TOKEN_VALUE (2^53).

    Rejects booleans, negatives, NaN/Inf, fractional floats, and malformed strings as
    None (unobserved) with truncated + 'corrupt_counter'. Rejects values > MAX_TOKEN_VALUE
    as None with truncated + saturated + 'counter_saturated'.
    """
    if value is None:
        return None
    if isinstance(value, bool):
        if acc is not None:
            acc.truncated = True
            acc.add_warning("corrupt_counter")
        return None
    if isinstance(value, int):
        number = value
    elif isinstance(value, float):
        if not math.isfinite(value) or value < 0 or not value.is_integer():
            if acc is not None:
                acc.truncated = True
                acc.add_warning("corrupt_counter")
            return None
        number = int(value)
    elif isinstance(value, str):
        s = value.strip()
        if not s or len(s) > 64 or "_" in s:
            if acc is not None:
                acc.truncated = True
                acc.add_warning("corrupt_counter")
            return None
        try:
            number = int(s, 10)
        except ValueError:
            try:
                f = float(s)
            except ValueError:
                if acc is not None:
                    acc.truncated = True
                    acc.add_warning("corrupt_counter")
                return None
            if not math.isfinite(f) or f < 0 or not f.is_integer():
                if acc is not None:
                    acc.truncated = True
                    acc.add_warning("corrupt_counter")
                return None
            number = int(f)
    else:
        if acc is not None:
            acc.truncated = True
            acc.add_warning("corrupt_counter")
        return None

    if number < 0:
        if acc is not None:
            acc.truncated = True
            acc.add_warning("corrupt_counter")
        return None
    if number > MAX_TOKEN_VALUE:
        if acc is not None:
            acc.truncated = True
            acc.saturated = True
            acc.add_warning("counter_saturated")
        return None
    return number


def optional_token(
    row: sqlite3.Row,
    col: str,
    present_cols: set[str],
    acc: Accumulator | None = None,
) -> int | None:
    if col not in present_cols or row[col] is None:
        return None
    return clamp_token(row[col], acc)


def bound_aggregate(value: int | None, acc: Accumulator) -> int | None:
    """Enforce the shared aggregate bound (Swift 64-bit Int.max) consistently."""
    if value is None:
        return None
    if value < 0 or value > MAX_AGGREGATE_VALUE:
        acc.truncated = True
        acc.saturated = True
        acc.add_warning("counter_saturated")
        return None
    return value


def round_scaled_tokens(scaled: int) -> int:
    """Round a SHARE_SCALE-scaled fixed-point integer to the nearest whole token
    using exact ties-to-even (denominator bounded at SHARE_SCALE = 10^6)."""
    return int(round(Fraction(scaled, SHARE_SCALE)))


def clean_model_name(value: Any) -> str:
    name = str(value or "unknown").strip() or "unknown"
    return name[:MAX_MODEL_NAME_LEN]


def clean_provider(value: Any) -> str:
    # Trim both before and after truncation so the key is canonical and idempotent.
    name = str(value or "").strip()[:32].strip()
    return name or "local"


def clean_epoch(value: Any, now_epoch: float | None = None) -> float | None:
    """Seconds-since-epoch or None. Accepts seconds or millis; rejects booleans, NaN,
    negatives, and timestamps more than FUTURE_SKEW_TOLERANCE_SECONDS (5 min) in the
    future. Slight positive skew in (now, now + 300s] clamps to anchor now."""
    if isinstance(value, bool):
        return None
    try:
        number = float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    if not math.isfinite(number) or number < 0:
        return None
    if number > 4102444800000:  # past year 2100 even in millis: garbage
        return None
    if number > 4102444800:  # past 2100-01-01 in seconds: must be millis
        number /= 1000.0
    reference = now_epoch if now_epoch is not None else dt.datetime.now().timestamp()
    if number > reference + FUTURE_SKEW_TOLERANCE_SECONDS:
        return None
    if number > reference:
        return reference
    return number


def finite_cost(value: Any, acc: Accumulator | None = None) -> float | None:
    """Validate a finite non-negative USD cost (int, float, or numeric TEXT) <= 1e12."""
    if value is None:
        return None
    if isinstance(value, bool):
        if acc is not None:
            acc.truncated = True
            acc.add_warning("corrupt_counter")
        return None
    if isinstance(value, (int, float)):
        try:
            num = float(value)
        except OverflowError:
            if acc is not None:
                acc.truncated = True
                acc.saturated = True
                acc.add_warning("counter_saturated")
            return None
    elif isinstance(value, str):
        s = value.strip()
        if not s or len(s) > 64 or "_" in s:
            if acc is not None:
                acc.truncated = True
                acc.add_warning("corrupt_counter")
            return None
        try:
            num = float(s)
        except ValueError:
            if acc is not None:
                acc.truncated = True
                acc.add_warning("corrupt_counter")
            return None
    else:
        if acc is not None:
            acc.truncated = True
            acc.add_warning("corrupt_counter")
        return None

    if not math.isfinite(num) or num < 0:
        if acc is not None:
            acc.truncated = True
            acc.add_warning("corrupt_counter")
        return None
    if num > 1e12:
        if acc is not None:
            acc.truncated = True
            acc.saturated = True
            acc.add_warning("counter_saturated")
        return None
    return num


def _add_bounded_cost(
    current: float | None, delta: float, acc: Accumulator | None = None
) -> float:
    total = (current or 0.0) + delta
    if not math.isfinite(total) or total > 1e12:
        if acc is not None:
            acc.truncated = True
            acc.saturated = True
            acc.add_warning("counter_saturated")
        return 1e12
    return total


def new_detail_bucket() -> dict[str, Any]:
    return {
        "rows": 0,
        "calls": None,
        "unknownCallRows": 0,
        "tokens": None,
        "partialTokens": False,
        "reasoning": None,
        "cacheRead": None,
        "cacheWrite": None,
        "estimatedUsd": None,
        "actualUsd": None,
        "latestStatusRows": {
            "estimated": 0,
            "actual": 0,
            "included": 0,
            "unknown": 0,
        },
    }


def add_detail(
    bucket: dict[str, Any],
    row: sqlite3.Row,
    total: int,
    row_has_tokens: bool,
    row_has_missing_component: bool,
    has_reasoning_col: bool,
    has_cache_read_col: bool,
    *,
    has_cache_write_col: bool = False,
    acc: Accumulator | None = None,
    parsed_calls: int | None = None,
    calls_parsed: bool = False,
    parsed_reasoning: int | None = None,
    reasoning_parsed: bool = False,
    parsed_cache_read: int | None = None,
    cache_read_parsed: bool = False,
    parsed_cache_write: int | None = None,
    cache_write_parsed: bool = False,
    parsed_est_cost: float | None = None,
    parsed_act_cost: float | None = None,
    costs_parsed: bool = False,
) -> None:
    bucket["rows"] += 1
    if calls_parsed:
        calls = parsed_calls
    else:
        raw_calls = row["api_call_count"]
        calls = None if raw_calls is None else clamp_token(raw_calls, acc)
    if calls is not None:
        bucket["calls"] = (bucket["calls"] or 0) + calls
    else:
        bucket["unknownCallRows"] += 1
    if row_has_tokens:
        bucket["tokens"] = (bucket["tokens"] or 0) + total
    if row_has_missing_component:
        bucket["partialTokens"] = True

    if has_reasoning_col:
        r_val = (
            parsed_reasoning
            if reasoning_parsed
            else (None if row["reasoning_tokens"] is None else clamp_token(row["reasoning_tokens"], acc))
        )
        if r_val is not None:
            bucket["reasoning"] = (bucket["reasoning"] or 0) + r_val
    if has_cache_read_col:
        c_val = (
            parsed_cache_read
            if cache_read_parsed
            else (None if row["cache_read_tokens"] is None else clamp_token(row["cache_read_tokens"], acc))
        )
        if c_val is not None:
            bucket["cacheRead"] = (bucket["cacheRead"] or 0) + c_val
    if has_cache_write_col:
        cw_val = (
            parsed_cache_write
            if cache_write_parsed
            else (None if row["cache_write_tokens"] is None else clamp_token(row["cache_write_tokens"], acc))
        )
        if cw_val is not None:
            bucket["cacheWrite"] = (bucket["cacheWrite"] or 0) + cw_val

    # Hermes UPSERT sums these independently; status only describes latest update.
    if costs_parsed:
        est_value = parsed_est_cost
        act_value = parsed_act_cost
    else:
        est_value = finite_cost(row["estimated_cost_usd"], acc)
        act_value = finite_cost(row["actual_cost_usd"], acc)

    status = row["cost_status"]
    if est_value is not None and (est_value > 0 or status == "estimated"):
        bucket["estimatedUsd"] = _add_bounded_cost(bucket["estimatedUsd"], est_value, acc)
    if act_value is not None and (act_value > 0 or status == "actual"):
        bucket["actualUsd"] = _add_bounded_cost(bucket["actualUsd"], act_value, acc)

    # Only classify a row under "estimated"/"actual" when its corresponding USD value is finite;
    # missing/corrupt USD rows fall into "unknown" so downstream unknown-cost gates fire accurately.
    if status == "estimated":
        status_key = "estimated" if est_value is not None else "unknown"
    elif status == "actual":
        status_key = "actual" if act_value is not None else "unknown"
    elif status == "included":
        status_key = "included"
    else:
        status_key = "unknown"
    bucket["latestStatusRows"][status_key] += 1


def _merge_detail_bucket(
    dst: dict[str, Any], src: dict[str, Any], acc: Accumulator | None = None
) -> None:
    dst_was_empty = dst["rows"] == 0
    dst_had_tokens = dst["rows"] > 0 and dst["tokens"] is not None
    dst_had_missing_only = dst["rows"] > 0 and dst["tokens"] is None
    src_had_missing_only = src["rows"] > 0 and src["tokens"] is None
    dst["rows"] += src["rows"]
    dst["unknownCallRows"] += src["unknownCallRows"]
    for key in ("calls", "reasoning", "cacheRead", "cacheWrite"):
        if src[key] is not None:
            dst[key] = (dst[key] or 0) + src[key]
    if src["tokens"] is not None:
        if src["rows"] > 0 or dst["rows"] == 0:
            dst["tokens"] = (dst["tokens"] or 0) + src["tokens"]
    elif dst_was_empty and src_had_missing_only:
        dst["tokens"] = None
    if (
        src["partialTokens"]
        or (dst_had_missing_only and src["tokens"] is not None and src["rows"] > 0)
        or (src_had_missing_only and dst_had_tokens)
    ):
        dst["partialTokens"] = True
    for key in ("estimatedUsd", "actualUsd"):
        if src[key] is not None:
            dst[key] = _add_bounded_cost(dst[key], src[key], acc)
    for k in ("estimated", "actual", "included", "unknown"):
        dst["latestStatusRows"][k] += src["latestStatusRows"][k]


def _merge_model_bucket(
    dst_bucket: dict[str, int | None],
    dst_missing: set[str],
    src_bucket: dict[str, int | None],
    src_missing: set[str],
) -> None:
    for key in MODEL_BUCKET_KEYS:
        val = src_bucket.get(key)
        if val is None:
            dst_missing.add(key)
        else:
            dst_bucket[key] = (dst_bucket[key] or 0) + val
            if key in src_missing:
                dst_missing.add(key)


def finalize_detail_bucket(bucket: dict[str, Any], acc: Accumulator) -> dict[str, Any]:
    out = dict(bucket)
    out["latestStatusRows"] = dict(bucket["latestStatusRows"])
    is_partial_tokens = bool(out.pop("partialTokens", False))
    for key in ("calls", "tokens", "reasoning", "cacheRead", "cacheWrite"):
        out[key] = bound_aggregate(out[key], acc)
    if out["tokens"] is not None and is_partial_tokens:
        out["partialTokens"] = True
    return out


def add_task_group(
    groups: dict[str, dict[str, Any]],
    name: Any,
    row: sqlite3.Row,
    total: int,
    row_has_tokens: bool,
    row_has_missing_component: bool,
    has_reasoning_col: bool,
    has_cache_read_col: bool,
    cap: int = MAX_TRACKED_BUCKETS,
    *,
    has_cache_write_col: bool = False,
    acc: Accumulator | None = None,
    parsed_calls: int | None = None,
    calls_parsed: bool = False,
    parsed_reasoning: int | None = None,
    reasoning_parsed: bool = False,
    parsed_cache_read: int | None = None,
    cache_read_parsed: bool = False,
    parsed_cache_write: int | None = None,
    cache_write_parsed: bool = False,
    parsed_est_cost: float | None = None,
    parsed_act_cost: float | None = None,
    costs_parsed: bool = False,
) -> None:
    key = clean_model_name(name)[:64].strip() or "unknown"
    if key not in groups and len(groups) >= cap:
        key = "other"
        if acc is not None:
            acc.truncated = True
            acc.add_warning("task_buckets_folded")
    target = groups.get(key)
    if target is None:
        target = new_detail_bucket()
        groups[key] = target
    add_detail(
        target,
        row,
        total,
        row_has_tokens=row_has_tokens,
        row_has_missing_component=row_has_missing_component,
        has_reasoning_col=has_reasoning_col,
        has_cache_read_col=has_cache_read_col,
        has_cache_write_col=has_cache_write_col,
        acc=acc,
        parsed_calls=parsed_calls,
        calls_parsed=calls_parsed,
        parsed_reasoning=parsed_reasoning,
        reasoning_parsed=reasoning_parsed,
        parsed_cache_read=parsed_cache_read,
        cache_read_parsed=cache_read_parsed,
        parsed_cache_write=parsed_cache_write,
        cache_write_parsed=cache_write_parsed,
        parsed_est_cost=parsed_est_cost,
        parsed_act_cost=parsed_act_cost,
        costs_parsed=costs_parsed,
    )


def allocate_integer_breakdown(shares: dict[str, int], target_total: int) -> dict[str, int]:
    """Deterministic largest-remainder (Hamilton) allocation over SHARE_SCALE-scaled
    daily shares so per-model counts reconcile exactly with the displayed daily total."""
    if not shares:
        return {}
    floors: dict[str, int] = {}
    remainders: list[tuple[int, str]] = []
    for name, scaled in shares.items():
        if scaled <= 0:
            floors[name] = 0
            remainders.append((0, name))
        else:
            floor_val, rem = divmod(scaled, SHARE_SCALE)
            floors[name] = floor_val
            remainders.append((rem, name))
    deficit = target_total - sum(floors.values())
    if deficit > 0:
        remainders.sort(key=lambda item: (-item[0], item[1]))
        for _, name in remainders[:deficit]:
            floors[name] += 1
    elif deficit < 0:
        remainders.sort(key=lambda item: (item[0], item[1]))
        for _, name in remainders[:-deficit]:
            if floors[name] > 0:
                floors[name] -= 1
    return floors


def merge_date_intervals(intervals: Iterable[tuple[dt.date, dt.date]]) -> list[tuple[dt.date, dt.date]]:
    """Merge overlapping or adjacent date intervals using ordinal math (safe at date.min/max)."""
    ordered = sorted(intervals)
    if not ordered:
        return []
    merged: list[tuple[dt.date, dt.date]] = [ordered[0]]
    for start, end in ordered[1:]:
        prev_start, prev_end = merged[-1]
        if start.toordinal() <= prev_end.toordinal() + 1:
            if end > prev_end:
                merged[-1] = (prev_start, end)
        else:
            merged.append((start, end))
    return merged


def _merge_index_ranges(ranges: list[tuple[int, int]]) -> list[tuple[int, int]]:
    if not ranges:
        return []
    ordered = sorted(ranges)
    merged: list[tuple[int, int]] = [ordered[0]]
    for lo, hi in ordered[1:]:
        prev_lo, prev_hi = merged[-1]
        if lo <= prev_hi:
            if hi > prev_hi:
                merged[-1] = (prev_lo, hi)
        else:
            merged.append((lo, hi))
    return merged


def tail_dates_from_intervals(merged: list[tuple[dt.date, dt.date]], limit: int) -> list[str]:
    """Materialize up to `limit` latest dates using ordinals (never underflows dt.date.min)."""
    if limit <= 0 or not merged:
        return []
    collected: list[str] = []
    for start, end in reversed(merged):
        start_ord = start.toordinal()
        end_ord = end.toordinal()
        for ord_day in range(end_ord, start_ord - 1, -1):
            collected.append(day_string(dt.date.fromordinal(ord_day)))
            if len(collected) >= limit:
                break
        if len(collected) >= limit:
            break
    collected.reverse()
    return collected


class Accumulator:
    """Everything the panel can be shown, gathered across every store."""

    def __init__(self) -> None:
        # Bounded fixed-point (SHARE_SCALE) daily token shares: O(1) accumulation.
        self.tokens_by_day: dict[dt.date, int] = {}
        self.tokens_by_day_floor: dict[dt.date, int] = {}
        self.days_with_observed_tokens: set[dt.date] = set()
        self.days_with_missing_tokens: set[dt.date] = set()
        self.active_intervals: list[tuple[dt.date, dt.date]] = []
        self._merged_active_count = 0
        self._pending_active_intervals = 0
        self.tokens_by_model: dict[str, dict[str, int | None]] = {}
        self.model_missing_components: dict[str, set[str]] = {}
        self.today_tokens_by_model: dict[str, int] = {}
        self.today_tokens_by_model_floor: dict[str, int] = {}
        self.provider_tokens: dict[str, int] = {}
        self.provider_has_tokens: set[str] = set()
        self.provider_missing_tokens: set[str] = set()
        self.provider_sub_tokens: dict[str, int] = {}
        self.session_days: set[dt.date] = set()
        self.total_sessions = 0
        self.total_prompts = 0
        self.today_sessions = 0
        self.today_prompts = 0
        self.today_total_tokens_scaled = 0
        self.today_total_tokens_floor_scaled = 0
        self.usage_rows = 0
        self.days_scanned = 0
        self.details = new_detail_bucket()
        self.task_details: dict[str, dict[str, Any]] = {}
        self.provider_details: dict[str, dict[str, Any]] = {}
        self.truncated = False
        self.saturated = False
        self.warnings: set[str] = set()
        self.has_sessions_section = False
        self.has_messages_section = False
        self.has_usage_section = False
        self.has_observed_tokens = False
        self.has_today_sessions = False
        self.checkpoint_multiday_used = 0
        self.checkpoint_multiday_fallback = 0

    def add_warning(self, code: str) -> None:
        if len(self.warnings) < MAX_WARNINGS or code in self.warnings:
            self.warnings.add(code)

    def add_tokens(self, model: str, bucket: dict[str, int | None]) -> None:
        if model not in self.tokens_by_model and len(self.tokens_by_model) >= MAX_TRACKED_BUCKETS:
            model = "other"
            self.truncated = True
            self.add_warning("model_buckets_folded")
        target = self.tokens_by_model.get(model)
        if target is None:
            target = empty_bucket()
            self.tokens_by_model[model] = target
        missing = self.model_missing_components.get(model)
        if missing is None:
            missing = set()
            self.model_missing_components[model] = missing
        for key, value in bucket.items():
            if value is None:
                missing.add(key)
            else:
                target[key] = (target[key] or 0) + value

    def resolve_provider_key(self, raw_provider: Any) -> str:
        """Derive the canonical provider key ONCE for both providerUsage and
        details.providers; deterministic top-N folding happens in build_record()."""
        provider = clean_provider(raw_provider)
        if provider not in self.provider_tokens and len(self.provider_tokens) >= MAX_TRACKED_BUCKETS:
            provider = "other"
            self.truncated = True
            self.add_warning("provider_buckets_folded")
        return provider

    def add_active_interval(self, first: dt.date, last: dt.date) -> None:
        if last < first:
            last = first
        self.active_intervals.append((first, last))
        self._pending_active_intervals += 1
        # Batch compaction by pending insertions since last merge (amortized O(N log N))
        # so a large merged union never triggers per-row re-sorting (R7 #1).
        if self._pending_active_intervals >= max(4096, self._merged_active_count):
            self.active_intervals = merge_date_intervals(self.active_intervals)
            self._merged_active_count = len(self.active_intervals)
            self._pending_active_intervals = 0

    def add_day(
        self,
        day: dt.date,
        scaled_tokens: int,
        keep_daily_total: bool = True,
        floor_scaled_tokens: int | None = None,
    ) -> None:
        if scaled_tokens <= 0 and (floor_scaled_tokens is None or floor_scaled_tokens <= 0):
            return
        if keep_daily_total:
            if scaled_tokens > 0:
                self.tokens_by_day[day] = self.tokens_by_day.get(day, 0) + scaled_tokens
            fl = scaled_tokens if floor_scaled_tokens is None else floor_scaled_tokens
            if fl > 0:
                self.tokens_by_day_floor[day] = self.tokens_by_day_floor.get(day, 0) + fl
        else:
            self.add_active_interval(day, day)

    def add_today_model(
        self,
        model: str,
        scaled_tokens: int,
        floor_scaled_tokens: int | None = None,
    ) -> None:
        # Accumulate models up to MAX_TRACKED_BUCKETS; deterministic
        # top-N ranking + 'other' overflow folding happens in build_record() (R4 #2).
        if scaled_tokens > 0:
            target = model
            if target not in self.today_tokens_by_model and len(self.today_tokens_by_model) >= MAX_TRACKED_BUCKETS:
                target = "other"
                self.truncated = True
                self.add_warning("model_buckets_folded")
            self.today_tokens_by_model[target] = self.today_tokens_by_model.get(target, 0) + scaled_tokens
            self.today_total_tokens_scaled += scaled_tokens
        fl = scaled_tokens if floor_scaled_tokens is None else floor_scaled_tokens
        if fl > 0:
            target_fl = model
            if (
                target_fl not in self.today_tokens_by_model_floor
                and len(self.today_tokens_by_model_floor) >= MAX_TRACKED_BUCKETS
            ):
                target_fl = "other"
                self.truncated = True
                self.add_warning("model_buckets_folded")
            self.today_tokens_by_model_floor[target_fl] = (
                self.today_tokens_by_model_floor.get(target_fl, 0) + fl
            )
            self.today_total_tokens_floor_scaled += fl

    def merge(self, other: Accumulator) -> None:
        """Atomically merge a staged per-store Accumulator into this shared Accumulator."""
        for day, val in other.tokens_by_day.items():
            self.tokens_by_day[day] = self.tokens_by_day.get(day, 0) + val
        for day, val in other.tokens_by_day_floor.items():
            self.tokens_by_day_floor[day] = self.tokens_by_day_floor.get(day, 0) + val
        self.days_with_observed_tokens |= other.days_with_observed_tokens
        self.days_with_missing_tokens |= other.days_with_missing_tokens
        for first, last in other.active_intervals:
            self.add_active_interval(first, last)

        folded_models: set[str] = set()
        for model, bucket in other.tokens_by_model.items():
            target_model = model
            if target_model not in self.tokens_by_model and len(self.tokens_by_model) >= MAX_TRACKED_BUCKETS:
                target_model = "other"
                folded_models.add(model)
                self.truncated = True
                self.add_warning("model_buckets_folded")
            dst_bucket = self.tokens_by_model.setdefault(target_model, empty_bucket())
            dst_missing = self.model_missing_components.setdefault(target_model, set())
            _merge_model_bucket(
                dst_bucket,
                dst_missing,
                bucket,
                other.model_missing_components.get(model, set()),
            )

        for model, val in other.today_tokens_by_model.items():
            target_model = "other" if model in folded_models else model
            if (
                target_model not in self.today_tokens_by_model
                and len(self.today_tokens_by_model) >= MAX_TRACKED_BUCKETS
            ):
                target_model = "other"
                self.truncated = True
                self.add_warning("model_buckets_folded")
            self.today_tokens_by_model[target_model] = self.today_tokens_by_model.get(target_model, 0) + val
        for model, val in other.today_tokens_by_model_floor.items():
            target_model = "other" if model in folded_models else model
            if (
                target_model not in self.today_tokens_by_model_floor
                and len(self.today_tokens_by_model_floor) >= MAX_TRACKED_BUCKETS
            ):
                target_model = "other"
                self.truncated = True
                self.add_warning("model_buckets_folded")
            self.today_tokens_by_model_floor[target_model] = (
                self.today_tokens_by_model_floor.get(target_model, 0) + val
            )
        self.today_total_tokens_scaled += other.today_total_tokens_scaled
        self.today_total_tokens_floor_scaled += other.today_total_tokens_floor_scaled

        for provider, p_tokens in other.provider_tokens.items():
            target_provider = self.resolve_provider_key(provider)
            existed = target_provider in self.provider_tokens
            target_had_tokens = target_provider in self.provider_has_tokens
            src_has_tokens = provider in other.provider_has_tokens
            if existed and (target_had_tokens != src_has_tokens):
                self.provider_missing_tokens.add(target_provider)
            if src_has_tokens:
                self.provider_has_tokens.add(target_provider)
                self.provider_tokens[target_provider] = self.provider_tokens.get(target_provider, 0) + p_tokens
            else:
                self.provider_tokens.setdefault(target_provider, 0)
            if provider in other.provider_missing_tokens:
                self.provider_missing_tokens.add(target_provider)
            sub = other.provider_sub_tokens.get(provider, 0)
            if sub:
                self.provider_sub_tokens[target_provider] = self.provider_sub_tokens.get(target_provider, 0) + sub
            if provider in other.provider_details:
                _merge_detail_bucket(
                    self.provider_details.setdefault(target_provider, new_detail_bucket()),
                    other.provider_details[provider],
                    self,
                )

        if other.session_days:
            self.session_days |= other.session_days
            if len(self.session_days) > 730:
                self.session_days = set(sorted(self.session_days, reverse=True)[:730])
                self.truncated = True
                self.add_warning("session_days_capped")

        self.total_sessions += other.total_sessions
        self.total_prompts += other.total_prompts
        self.today_sessions += other.today_sessions
        self.today_prompts += other.today_prompts
        self.usage_rows += other.usage_rows
        self.days_scanned += other.days_scanned

        if other.has_usage_section:
            _merge_detail_bucket(self.details, other.details, self)
            if other.details["rows"] == 0 and other.details["tokens"] == 0:
                if self.details["rows"] == 0 and self.details["tokens"] is None:
                    self.details["tokens"] = 0

        for task, t_bucket in other.task_details.items():
            target_task = task
            if target_task not in self.task_details and len(self.task_details) >= MAX_TRACKED_BUCKETS:
                target_task = "other"
                self.truncated = True
                self.add_warning("task_buckets_folded")
            _merge_detail_bucket(
                self.task_details.setdefault(target_task, new_detail_bucket()),
                t_bucket,
                self,
            )

        self.truncated = self.truncated or other.truncated
        self.saturated = self.saturated or other.saturated
        for code in other.warnings:
            self.add_warning(code)
        self.has_sessions_section = self.has_sessions_section or other.has_sessions_section
        self.has_messages_section = self.has_messages_section or other.has_messages_section
        self.has_usage_section = self.has_usage_section or other.has_usage_section
        self.has_observed_tokens = self.has_observed_tokens or other.has_observed_tokens
        self.has_today_sessions = self.has_today_sessions or other.has_today_sessions
        self.checkpoint_multiday_used += other.checkpoint_multiday_used
        self.checkpoint_multiday_fallback += other.checkpoint_multiday_fallback


def fold_scaled_today_models(
    shares: dict[str, int], cap: int = MAX_MODELS, acc: Accumulator | None = None
) -> dict[str, int]:
    """Deterministically rank models by (-share, name) before folding overflow
    into 'other' so output never depends on hash seed or scan order (R4 #2)."""
    if len(shares) <= cap:
        return dict(shares)
    if acc is not None:
        acc.truncated = True
        acc.add_warning("model_buckets_folded")
    non_other = [
        (k, v)
        for k, v in sorted(shares.items(), key=lambda item: (-item[1], item[0]))
        if k != "other"
    ]
    keep_limit = max(0, cap - 1)
    kept = non_other[:keep_limit]
    overflow = shares.get("other", 0) + sum(v for _, v in non_other[keep_limit:])
    folded = dict(kept)
    if overflow > 0 or "other" in shares:
        folded["other"] = overflow
    return folded


def fold_model_buckets(
    models: dict[str, dict[str, int | None]],
    missing_map: dict[str, set[str]],
    cap: int = MAX_MODELS,
    acc: Accumulator | None = None,
) -> tuple[dict[str, dict[str, int | None]], dict[str, set[str]]]:
    """Deterministically rank models by (-total_tokens, name) and fold overflow
    into 'other', preserving exact token sums and missing-component metadata."""
    if len(models) <= cap:
        return (
            {k: dict(v) for k, v in models.items()},
            {k: set(missing_map.get(k, set())) for k in models},
        )
    if acc is not None:
        acc.truncated = True
        acc.add_warning("model_buckets_folded")
    non_other = [
        (k, v)
        for k, v in sorted(models.items(), key=_model_bucket_sort_key)
        if k != "other"
    ]
    keep_limit = max(0, cap - 1)
    kept = non_other[:keep_limit]
    overflow = non_other[keep_limit:]

    out_models = {k: dict(v) for k, v in kept}
    out_missing = {k: set(missing_map.get(k, set())) for k, _ in kept}

    other_bucket = empty_bucket()
    other_missing: set[str] = set()
    if "other" in models:
        _merge_model_bucket(
            other_bucket, other_missing, models["other"], missing_map.get("other", set())
        )
    for k, v in overflow:
        _merge_model_bucket(other_bucket, other_missing, v, missing_map.get(k, set()))
    out_models["other"] = other_bucket
    out_missing["other"] = other_missing
    return out_models, out_missing


def fold_provider_buckets(
    acc: Accumulator, cap: int = MAX_MODELS
) -> tuple[
    dict[str, int],
    set[str],
    set[str],
    dict[str, int],
    dict[str, dict[str, Any]],
]:
    """Deterministically rank providers by (-tokens, name) and fold overflow into
    'other' across BOTH providerUsage and details.providers in lockstep."""
    if len(acc.provider_tokens) <= cap:
        return (
            dict(acc.provider_tokens),
            set(acc.provider_has_tokens),
            set(acc.provider_missing_tokens),
            dict(acc.provider_sub_tokens),
            {k: dict(v, latestStatusRows=dict(v["latestStatusRows"])) for k, v in acc.provider_details.items()},
        )
    acc.truncated = True
    acc.add_warning("provider_buckets_folded")
    ranked_non_other = [
        p
        for p, _ in sorted(acc.provider_tokens.items(), key=lambda item: (-item[1], item[0]))
        if p != "other"
    ]
    keep_limit = max(0, cap - 1)
    kept = ranked_non_other[:keep_limit]
    overflow = ranked_non_other[keep_limit:]

    out_tokens: dict[str, int] = {}
    out_has: set[str] = set()
    out_missing: set[str] = set()
    out_sub: dict[str, int] = {}
    out_details: dict[str, dict[str, Any]] = {}

    for p in kept:
        out_tokens[p] = acc.provider_tokens[p]
        if p in acc.provider_has_tokens:
            out_has.add(p)
        if p in acc.provider_missing_tokens:
            out_missing.add(p)
        if p in acc.provider_sub_tokens:
            out_sub[p] = acc.provider_sub_tokens[p]
        if p in acc.provider_details:
            d = acc.provider_details[p]
            out_details[p] = dict(d, latestStatusRows=dict(d["latestStatusRows"]))

    fold_sources = (["other"] if "other" in acc.provider_tokens else []) + overflow
    other_tokens = 0
    other_sub = 0
    other_has_any = False
    other_missing_any = False
    other_unobserved_any = False
    other_detail = new_detail_bucket()
    for p in fold_sources:
        if p in acc.provider_has_tokens:
            other_has_any = True
            other_tokens += acc.provider_tokens.get(p, 0)
        else:
            other_unobserved_any = True
        if p in acc.provider_missing_tokens:
            other_missing_any = True
        other_sub += acc.provider_sub_tokens.get(p, 0)
        if p in acc.provider_details:
            _merge_detail_bucket(other_detail, acc.provider_details[p], acc)

    out_tokens["other"] = other_tokens
    if other_has_any:
        out_has.add("other")
    if other_missing_any or (other_has_any and other_unobserved_any):
        out_missing.add("other")
    if other_sub:
        out_sub["other"] = other_sub
    out_details["other"] = other_detail
    return out_tokens, out_has, out_missing, out_sub, out_details


def fold_task_buckets(
    task_details: dict[str, dict[str, Any]],
    cap: int = MAX_TASKS,
    acc: Accumulator | None = None,
) -> dict[str, dict[str, Any]]:
    """Deterministically rank tasks by (-tokens, -rows, name) and fold overflow into 'other'."""
    if len(task_details) <= cap:
        return {
            k: dict(v, latestStatusRows=dict(v["latestStatusRows"]))
            for k, v in task_details.items()
        }
    if acc is not None:
        acc.truncated = True
        acc.add_warning("task_buckets_folded")
    ranked_non_other = [
        (k, v)
        for k, v in sorted(
            task_details.items(),
            key=lambda item: (-(item[1]["tokens"] or 0), -item[1]["rows"], item[0]),
        )
        if k != "other"
    ]
    keep_limit = max(0, cap - 1)
    kept = ranked_non_other[:keep_limit]
    overflow = ranked_non_other[keep_limit:]

    out = {
        k: dict(v, latestStatusRows=dict(v["latestStatusRows"]))
        for k, v in kept
    }
    other_bucket = new_detail_bucket()
    if "other" in task_details:
        _merge_detail_bucket(other_bucket, task_details["other"], acc)
    for _, v in overflow:
        _merge_detail_bucket(other_bucket, v, acc)
    out["other"] = other_bucket
    return out


def _sql_valid_day(value: Any, now_epoch: float) -> str | None:
    """SQLite UDF validating integer, float, or numeric-text timestamps with the
    exact same rules as clean_epoch() (R5 #3). Rejects malformed text, negatives,
    NaN/Inf, and timestamps past now_epoch + FUTURE_SKEW_TOLERANCE_SECONDS."""
    ts = clean_epoch(value, now_epoch)
    if ts is None:
        return None
    try:
        day = dt.date.fromtimestamp(ts)
        max_valid_day = dt.date.fromtimestamp(now_epoch)
    except (OSError, OverflowError, ValueError):
        return None
    if not is_valid_calendar_day(day, max_valid_day):
        return None
    return day_string(day)


def _sql_in_window(
    now_epoch: float, start_epoch: float, end_epoch: float, *values: Any
) -> int:
    """SQLite UDF checking whether the first valid normalized timestamp among
    *values falls in [start_epoch, end_epoch) using clean_epoch() (R6 #1)."""
    for value in values:
        if value is None:
            continue
        ts = clean_epoch(value, now_epoch)
        if ts is not None:
            return 1 if start_epoch <= ts < end_epoch else 0
    return 0


def _register_sql_helpers(conn: sqlite3.Connection) -> None:
    try:
        conn.create_function("hu_valid_day", 2, _sql_valid_day, deterministic=True)
        conn.create_function("hu_in_window", -1, _sql_in_window, deterministic=True)
    except TypeError:
        conn.create_function("hu_valid_day", 2, _sql_valid_day)
        conn.create_function("hu_in_window", -1, _sql_in_window)


def _register_day_window(
    conn: sqlite3.Connection, anchor_now: float, today_start: float, tomorrow_start: float
) -> None:
    """Register hu_in_day(*values) and hu_in_day_at(target_idx, *values): the in-window
    tests of one scan, with bounds bound here instead of repeating parameters on every
    TEXT range (R16 #1-#2, #6.14)."""
    def in_day(*values: Any) -> int:
        return _sql_in_window(anchor_now, today_start, tomorrow_start, *values)

    def in_day_at(target_idx: int, *values: Any) -> int:
        for i, value in enumerate(values):
            if value is None:
                continue
            ts = clean_epoch(value, anchor_now)
            if ts is not None:
                return 1 if (i == target_idx and today_start <= ts < tomorrow_start) else 0
        return 0

    try:
        conn.create_function("hu_in_day", -1, in_day, deterministic=True)
        conn.create_function("hu_in_day_at", -1, in_day_at, deterministic=True)
    except TypeError:
        conn.create_function("hu_in_day", -1, in_day)
        conn.create_function("hu_in_day_at", -1, in_day_at)


def _quote_sql_ident(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def _is_text_affinity_column(conn: sqlite3.Connection, table: str, col: str) -> bool:
    """Apply SQLite column affinity rule 3.1 to detect TEXT-affinity columns (R9 #2).
    TEXT-affinity columns coerce numbers to text, so forcing numeric/text index range
    branches would walk all historical text rows."""
    try:
        rows = conn.execute(f"PRAGMA table_info({table})").fetchall()
    except sqlite3.Error:
        return False
    target = col.lower()
    for row in rows:
        if str(row["name"]).lower() == target:
            declared = str(row["type"] or "").upper()
            if "INT" in declared:
                return False
            return "CHAR" in declared or "CLOB" in declared or "TEXT" in declared
    return False


def _verify_range_index(
    conn: sqlite3.Connection,
    table: str,
    idx_name: str,
    col: str,
    *,
    require_role: bool = False,
) -> bool:
    """Verify via SQLite's planner that INDEXED BY `idx_name` performs a B-tree
    range SEARCH on `col COLLATE BINARY` (and `role=?` without changing role
    collation semantics when `require_role` is True) (R8 #2, R8 #3, R9 #1)."""
    quoted = _quote_sql_ident(idx_name)
    prefix = "role = 'user' AND " if require_role else ""
    sql = (
        f"EXPLAIN QUERY PLAN SELECT 1 FROM {table} INDEXED BY {quoted}"
        f" WHERE {prefix}{col} COLLATE BINARY >= ? AND {col} COLLATE BINARY < ?"
    )
    try:
        rows = conn.execute(sql, (1.0, 2.0)).fetchall()
    except sqlite3.Error:
        return False
    details = " | ".join(str(r[3]) for r in rows)
    has_search = "SEARCH " in details and (
        "USING INDEX" in details
        or "USING COVERING INDEX" in details
        or "USING PRIMARY KEY" in details
    )
    has_range = f"{col}>" in details or f"{col}<" in details
    has_role = (not require_role) or ("role=?" in details)
    return has_search and has_range and has_role


def _usable_indexes(
    conn: sqlite3.Connection, table: str
) -> list[tuple[str, list[tuple[str, str]]]]:
    """Return `(name, key_columns)` for every non-partial index on `table`, where `key_columns`
    are the (column, collation) key columns reported by index_xinfo (R8 #2, R8 #3, R9 #1)."""
    try:
        indexes = conn.execute(f"PRAGMA index_list({table})").fetchall()
    except sqlite3.Error:
        return []
    usable: list[tuple[str, list[tuple[str, str]]]] = []
    for idx in indexes:
        if idx["partial"]:
            continue
        idx_name = str(idx["name"])
        try:
            key_cols = [
                (r["name"], str(r["coll"] or "BINARY").upper())
                for r in conn.execute(f"PRAGMA index_xinfo({_quote_sql_ident(idx_name)})").fetchall()
                if r["key"]
            ]
        except sqlite3.Error:
            continue
        if key_cols:
            usable.append((idx_name, key_cols))
    return usable


def _select_text_index(conn: sqlite3.Connection, table: str, col: str) -> str | None:
    """Return the first verified non-partial BINARY index on TEXT-affinity `col` of a UTF-8 database,
    whose key order lets `_text_window_branches()` seek to today's rows, or None (R10 #1, R12 #2,
    R14 #1-#3, R15 #2).

    BINARY collation orders the stored bytes and `_text_window_branches()` reasons about UTF-8
    bytes, under which every non-ASCII character sorts after every ASCII one. A UTF-16 database
    orders the same text differently (in UTF-16LE a non-ASCII digit can sort below an ASCII digit),
    so there the lean scan is the only correct source."""
    try:
        if str(conn.execute("PRAGMA encoding").fetchone()[0]).upper() != "UTF-8":
            return None
    except sqlite3.Error:
        return None
    for idx_name, key_cols in _usable_indexes(conn, table):
        if key_cols[0] == (col, "BINARY") and _verify_range_index(conn, table, idx_name, col):
            return idx_name
    return None


def _text_window_branches(
    col: str,
    today_start: float,
    tomorrow_start: float,
    anchor_now: float | None = None,
) -> list[tuple[str, tuple[str, ...]]]:
    """Return pairwise-disjoint BINARY index ranges on TEXT-affinity `col` that together hold every
    text timestamp `clean_epoch()` can place in [today_start, tomorrow_start) (R14 #1-#3, R15 #1, #3,
    R16 #1-#2).

    A text timestamp is a float()-parsable string: an epoch number written in ASCII digits with
    optional underscores, a decimal point and an exponent, or with a decimal digit in another script.
    Strings of equal width sort lexicographically in numeric order, so an index on `col` can seek
    to them. `lo` is one second before the window, because float() can round a value just below
    midnight up to midnight. With `lo` and `hi` of equal width w the ranges are:
      * (< '0') and ['0', '1'): sign, whitespace, leading-dot and leading-zero forms;
      * [lo, hi) and, for every scale, [p + '.' + rest, top) for a value written as a decimal
        mantissa, with `p` the lower bound's integer part: the digit strings of the window, seconds
        or millis, with whatever follows the digits. `top` is the upper bound where it has the same
        integer part, and p + '/' past its last digit otherwise. The short mantissas made of the
        lower bound's leading digits (`17e8` or `1.7e9` on a day that starts just below 1.8e9) sort
        inside those spans but are below the window, so their exponent-letter intervals are cut out;
      * for every proper prefix of `hi`, and of the upper bound at each scale that ends there, what
        can follow the prefix without a smaller digit, since that sorts past the prefix's digit
        continuations: an exponent letter when the prefix's digits alone are an in-window mantissa
        (`1781593e3`), an underscore and a digit in another script when any in-window number starts
        with these digits. Each gets its own range, so an old `1e+09` or a future `1.9e+09` is in
        none of them;
      * [U+0080, +inf): strings that start with a non-ASCII character.
    Any other spelling of an in-window value lies inside the digit ranges: compare it with `hi` at
    its first differing character, which is a smaller digit or a decimal point. A day needs about
    170 ranges, each one index seek: together about 6,000 VM ops.
    `hu_in_day()`, the window test of `hu_in_window()` with its bounds fixed, stays the final filter.
    A window that crosses a digit width has no shared leading digits; it falls back to one non-NULL
    text range."""
    c = f"{col} COLLATE BINARY"
    lo = str(max(0, int(today_start) - 1))
    if (
        anchor_now is not None
        and today_start <= anchor_now < tomorrow_start
        and anchor_now + FUTURE_SKEW_TOLERANCE_SECONDS >= tomorrow_start
    ):
        effective_hi = max(tomorrow_start, anchor_now + FUTURE_SKEW_TOLERANCE_SECONDS)
        hi = str(int(effective_hi) + 1)
    else:
        hi = str(int(tomorrow_start))
    if len(lo) != len(hi):
        return [(f"{c} >= ?", ("",))]
    low, high = int(lo), int(hi)
    width = len(lo)
    non_ascii = chr(0x80)  # U+0080: in UTF-8, the first key past every ASCII string
    between = f"{c} >= ? AND {c} < ?"

    def raised(prefix: str) -> str:
        return prefix[:-1] + chr(ord(prefix[-1]) + 1)  # '9' + 1 is ':'

    branches: list[tuple[str, tuple[str, ...]]] = [
        (f"{c} < ?", ("0",)),
        (between, ("0", "1")),
    ]

    def digit_span(start: str, stop: str, below: list[str]) -> None:
        """Add [start, stop) without the exponent-letter intervals that follow each prefix in
        `below`: a short mantissa made of the lower bound's leading digits (`17e8` on a day that
        starts just below 1.8e9) is below the window, and those intervals hold nothing else."""
        cursor = start
        for a, b in sorted((q + e, q + chr(ord(e) + 1)) for q in below for e in "Ee"):
            if a >= stop:
                break
            if a > cursor:
                branches.append((between, (cursor, a)))
            cursor = max(cursor, b)
        if cursor < stop:
            branches.append((between, (cursor, stop)))

    def continuations(text: str, digits: str) -> None:
        """Add the ranges for what may follow the leading digits `digits` of a timestamp, written
        `text` there, when the next character is not a digit."""
        span = 10 ** (width - len(digits))
        first = int(digits) * span
        if first < high and first + span - 1 >= low:  # some number with these leading digits is in the window
            branches.append((between, (text + "_", text + "`")))
            branches.append((between, (text + non_ascii, raised(text))))
        if low <= first < high:  # the digits alone, times a power of ten, are an in-window mantissa
            branches.append((between, (text + "E", text + "F")))
            branches.append((between, (text + "e", text + "f")))

    for k in range(1, width):
        continuations(hi[:k], hi[:k])
    digit_span(lo, hi, [lo[:k] for k in range(1, width)])
    for i in range(1, width):
        # The decimal block of the lower bound's integer part. Past its last digit the block is
        # open; where the upper bound has the same integer part, it ends at the upper bound instead.
        stop = lo[:i] + "/" if lo[:i] != hi[:i] else hi[:i] + "." + hi[i:]
        digit_span(lo[:i] + "." + lo[i:], stop, [lo[:i] + "." + lo[i : i + j] for j in range(width - i)])
        if lo[:i] == hi[:i]:
            # Above that end of the block, only what sorts past its digit continuations can follow.
            for j in range(width - i):
                continuations(hi[:i] + "." + hi[i : i + j], hi[: i + j])
    branches.append((f"{c} >= ?", (non_ascii,)))
    return branches

def _window_rows(
    table: str,
    col: str,
    range_index: str | None,
    text_index: str | None,
    anchor_now: float,
    today_start: float,
    tomorrow_start: float,
) -> tuple[list[str], list[Any]]:
    """Return `(from_where, params)`: pairwise-disjoint FROM/WHERE clauses whose UNION ALL is the
    in-window rows of `table` (R6 #1-R14 #3).

    A numeric-capable column uses the three indexable range branches on a verified BINARY index.
    A TEXT-affinity column uses the lexicographic ranges of `_text_window_branches()` on a verified
    index, which seek past old, NULL and unparseable text whatever the table's size or keys.
    Without a usable index the lean UDF-only scan of the whole table is the only correct source."""
    udf = f"hu_in_window(?, ?, ?, {col}) = 1"
    if range_index is not None:
        idx = _quote_sql_ident(range_index)
        clauses: list[str] = []
        params: list[Any] = []
        for cond, cparams in _window_range_branches(col, anchor_now, today_start, tomorrow_start):
            clauses.append(f"FROM {table} INDEXED BY {idx} WHERE {cond}")
            params.extend(cparams)
        return clauses, params
    if text_index is not None:
        # hu_in_day() carries the window, so each range binds only its own bounds: with about 200
        # ranges, three window parameters per range would pass this SQLite build's limit of 2,000.
        idx = _quote_sql_ident(text_index)
        clauses = []
        params = []
        for cond, cparams in _text_window_branches(col, today_start, tomorrow_start, anchor_now):
            clauses.append(f"FROM {table} INDEXED BY {idx} WHERE {cond} AND hu_in_day({col}) = 1")
            params.extend(cparams)
        return clauses, params
    return [f"FROM {table} WHERE {udf}"], [anchor_now, today_start, tomorrow_start]



def _select_column_window_index(
    conn: sqlite3.Connection, table: str, col: str
) -> tuple[str | None, str | None]:
    """Return `(range_index, text_index)` for a single timestamp column."""
    if _is_text_affinity_column(conn, table, col):
        return None, _select_text_index(conn, table, col)
    return _select_window_indexes(conn, table, col)[0], None


def _window_rows_multi(
    conn: sqlite3.Connection,
    table: str,
    cols: list[str],
    anchor_now: float,
    today_start: float,
    tomorrow_start: float,
    *,
    max_clauses: int = 250,
) -> tuple[list[str], list[Any]]:
    """Build pairwise-disjoint FROM/WHERE clauses for one or more priority-ordered
    timestamp columns (matching `hu_in_window(now, start, end, *cols) = 1`).

    Uses verified per-column indexes whenever EVERY column in `cols` has a usable
    numeric or UTF-8 BINARY text index and the total compound-SELECT clause count
    stays within `max_clauses` (safely below SQLite's 500-term compound limit);
    otherwise falls back to the lean single-scan UDF query (#6.14).
    """
    if len(cols) == 1:
        range_idx, text_idx = _select_column_window_index(conn, table, cols[0])
        return _window_rows(
            table, cols[0], range_idx, text_idx, anchor_now, today_start, tomorrow_start
        )

    times_csv = ", ".join(cols)
    col_indexes = [_select_column_window_index(conn, table, col) for col in cols]
    if all((r_idx is not None or t_idx is not None) for r_idx, t_idx in col_indexes):
        clauses: list[str] = []
        params: list[Any] = []
        for k, (col, (range_idx, text_idx)) in enumerate(zip(cols, col_indexes)):
            if range_idx is not None:
                idx = _quote_sql_ident(range_idx)
                for cond, cparams in _window_range_branches(col, anchor_now, today_start, tomorrow_start):
                    disjoint_guard = "" if k == 0 else f" AND hu_in_day_at({k}, {times_csv}) = 1"
                    clauses.append(f"FROM {table} INDEXED BY {idx} WHERE {cond}{disjoint_guard}")
                    params.extend(cparams)
            elif text_idx is not None:
                idx = _quote_sql_ident(text_idx)
                for cond, cparams in _text_window_branches(col, today_start, tomorrow_start, anchor_now):
                    clauses.append(
                        f"FROM {table} INDEXED BY {idx} WHERE {cond} AND hu_in_day_at({k}, {times_csv}) = 1"
                    )
                    params.extend(cparams)
            if len(clauses) > max_clauses:
                break
        if len(clauses) <= max_clauses:
            return clauses, params

    return [f"FROM {table} WHERE hu_in_window(?, ?, ?, {times_csv}) = 1"], [
        anchor_now,
        today_start,
        tomorrow_start,
    ]


def _select_window_indexes(
    conn: sqlite3.Connection,
    table: str,
    col: str,
    *,
    include_role_composite: bool = False,
) -> tuple[str | None, str | None]:
    """Return `(single_col_index, prompt_index)` for `table` on `col` (R8 #2, R8 #3, R9 #1-#2)."""
    if _is_text_affinity_column(conn, table, col):
        return None, None
    single_candidates: list[str] = []
    composite_candidates: list[str] = []
    for idx_name, key_cols in _usable_indexes(conn, table):
        if key_cols[0][0] == col and key_cols[0][1] == "BINARY":
            single_candidates.append(idx_name)
        elif (
            include_role_composite
            and len(key_cols) >= 2
            and key_cols[0][0] == "role"
            and key_cols[1][0] == col
            and key_cols[1][1] == "BINARY"
        ):
            composite_candidates.append(idx_name)

    single_idx: str | None = None
    for idx_name in single_candidates:
        if _verify_range_index(conn, table, idx_name, col, require_role=False):
            single_idx = idx_name
            break

    prompt_idx: str | None = None
    if include_role_composite:
        for idx_name in composite_candidates:
            if _verify_range_index(conn, table, idx_name, col, require_role=True):
                prompt_idx = idx_name
                break
        if prompt_idx is None:
            prompt_idx = single_idx
    return single_idx, prompt_idx


def _window_range_branches(
    col: str, anchor_now: float, today_start: float, tomorrow_start: float
) -> list[tuple[str, tuple[Any, ...]]]:
    """Return 3 pairwise-disjoint, indexable SQLite predicates using explicit
    COLLATE BINARY on `col` covering numeric seconds, numeric milliseconds, and
    text/blob timestamps normalized via clean_epoch() (R7 #2, R8 #3)."""
    effective_hi = (
        max(tomorrow_start, anchor_now + FUTURE_SKEW_TOLERANCE_SECONDS)
        if today_start <= anchor_now < tomorrow_start
        else tomorrow_start
    )
    sec_lo = max(0.0, today_start)
    sec_hi = min(4102444800.0, effective_hi)
    ms_lo = max(4102444800.0, today_start * 1000.0 - 1.0)
    ms_hi = min(4102444800000.0, effective_hi * 1000.0 + 1.0)
    win = (anchor_now, today_start, tomorrow_start)
    c_bin = f"{col} COLLATE BINARY"
    return [
        (
            f"{c_bin} >= ? AND {c_bin} <= ? AND {c_bin} <= 4102444800"
            f" AND typeof({col}) IN ('integer', 'real')"
            f" AND hu_in_window(?, ?, ?, {col}) = 1",
            (sec_lo, sec_hi, *win),
        ),
        (
            f"{c_bin} > 4102444800 AND {c_bin} >= ? AND {c_bin} <= ?"
            f" AND typeof({col}) IN ('integer', 'real')"
            f" AND hu_in_window(?, ?, ?, {col}) = 1",
            (ms_lo, ms_hi, *win),
        ),
        (
            f"{c_bin} >= '' AND hu_in_window(?, ?, ?, {col}) = 1",
            win,
        ),
    ]


def message_day_weights(
    conn: sqlite3.Connection,
    session_ids: Iterable[str],
    acc: Accumulator | None = None,
    now_epoch: float | None = None,
    *,
    model_weights_out: dict[tuple[str, str], dict[dt.date, int]] | None = None,
) -> dict[str, dict[dt.date, int]]:
    """Assistant messages per session per local day — the activity shape used
    to place a session's token counters on the calendar.

    Validates source timestamps (integer, real, or numeric text) via
    hu_valid_day/clean_epoch against [0, now_epoch + FUTURE_SKEW_TOLERANCE_SECONDS]
    BEFORE counting weights (R4 #4, R5 #3), excludes _compressed_summary rows when
    present, and charges excluded groups to MAX_DAY_GROUPS (R2 #7).

    When `model_weights_out` is provided and `messages` has a `model` column,
    also populates per-(session_id, clean_model) day weights in the same query
    so multi-model sessions don't bleed tokens across models' active days.
    """
    ids = list(dict.fromkeys(s for value in session_ids if value is not None and (s := str(value))))
    if not ids:
        return {}
    try:
        if not has_table(conn, "messages"):
            return {}
        msg_cols = columns(conn, "messages")
    except sqlite3.Error as error:
        _record_sqlite_error(acc, error, "messages schema")
        return {}
    if not {"session_id", "role", "timestamp"}.issubset(msg_cols):
        return {}

    compressed = (
        " AND COALESCE(_compressed_summary, 0) = 0"
        if "_compressed_summary" in msg_cols
        else ""
    )
    use_model_col = model_weights_out is not None and "model" in msg_cols

    _register_sql_helpers(conn)
    reference_now = now_epoch if now_epoch is not None else dt.datetime.now().timestamp()
    max_valid_day = dt.date.fromtimestamp(reference_now)

    weights: dict[str, dict[dt.date, int]] = {}
    session_models: dict[str, set[str]] = {}
    groups = 0
    for start in range(0, len(ids), 400):
        remaining = MAX_DAY_GROUPS - groups
        if remaining <= 0:
            if acc is not None:
                acc.truncated = True
                acc.add_warning("usage_rows_capped")
            return weights
        chunk = ids[start : start + 400]
        placeholders = ",".join("?" for _ in chunk)
        last_session: str | None = None
        try:
            if use_model_col:
                rows = conn.execute(
                    "SELECT session_id AS session_id,"
                    " model AS model,"
                    " hu_valid_day(timestamp, ?) AS day,"
                    " COUNT(*) AS messages"
                    f" FROM messages WHERE role = 'assistant'{compressed} AND session_id IN ({placeholders})"
                    " GROUP BY session_id, model, day"
                    f" ORDER BY session_id, day, model LIMIT {remaining + 1}",
                    [reference_now, *chunk],
                )
            else:
                rows = conn.execute(
                    "SELECT session_id AS session_id,"
                    " hu_valid_day(timestamp, ?) AS day,"
                    " COUNT(*) AS messages"
                    f" FROM messages WHERE role = 'assistant'{compressed} AND session_id IN ({placeholders})"
                    " GROUP BY session_id, day"
                    f" ORDER BY session_id, day LIMIT {remaining + 1}",
                    [reference_now, *chunk],
                )
            for row in rows:
                session = str(row["session_id"])
                last_session = session
                if groups >= MAX_DAY_GROUPS:
                    if acc is not None:
                        acc.truncated = True
                        acc.add_warning("usage_rows_capped")
                    # Discard partial weight set for the session cut short by the cap.
                    weights.pop(session, None)
                    if use_model_col and model_weights_out is not None:
                        for cm in session_models.pop(session, ()):
                            model_weights_out.pop((session, cm), None)
                    return weights
                groups += 1
                day = parse_iso_day(row["day"])
                if day is None or not is_valid_calendar_day(day, max_valid_day):
                    if acc is not None:
                        acc.truncated = True
                        acc.add_warning("invalid_timestamp")
                    continue
                cnt = int(row["messages"] or 0)
                bucket = weights.setdefault(session, {})
                bucket[day] = bucket.get(day, 0) + cnt
                if use_model_col and model_weights_out is not None:
                    raw_m = row["model"]
                    if raw_m is not None:
                        raw_s = raw_m if type(raw_m) is str else str(raw_m)
                        if raw_s.strip():
                            cm = clean_model_name(raw_s)
                            session_models.setdefault(session, set()).add(cm)
                            m_bucket = model_weights_out.setdefault((session, cm), {})
                            m_bucket[day] = m_bucket.get(day, 0) + cnt
        except sqlite3.Error as error:
            if last_session is not None:
                weights.pop(last_session, None)
                if use_model_col and model_weights_out is not None:
                    for cm in session_models.pop(last_session, ()):
                        model_weights_out.pop((last_session, cm), None)
            _record_sqlite_error(acc, error, "messages day weights")
            return weights
    return weights


def _precompute_recent_bounds(
    recent_start: dt.date, today: dt.date
) -> tuple[tuple[tuple[dt.date, float, float, int, int, int, int], ...], int]:
    """Precompute exact float and IEEE-754 binary-ratio boundaries for each day
    in [recent_start, today] once per store scan (R6 #2)."""
    bounds: list[tuple[dt.date, float, float, int, int, int, int]] = []
    max_bound_k = 0
    day = recent_start
    one_day = dt.timedelta(days=1)
    while day <= today:
        low_f = day_start_epoch(day)
        next_day = day + one_day
        high_f = day_start_epoch(next_day)
        ln, ld = low_f.as_integer_ratio()
        hn, hd = high_f.as_integer_ratio()
        lk = ld.bit_length() - 1
        hk = hd.bit_length() - 1
        if lk > max_bound_k:
            max_bound_k = lk
        if hk > max_bound_k:
            max_bound_k = hk
        bounds.append((day, low_f, high_f, ln, lk, hn, hk))
        day = next_day
    return tuple(bounds), max_bound_k


def _verified_day_bracket(day: dt.date) -> tuple[float, float, dt.date] | None:
    """Return (lo, hi_safe, day) when [lo, hi_safe) maps linearly and
    unambiguously to `day` via dt.date.fromtimestamp() (exact 86400s day with
    identical UTC offset across the day and midnight boundary); otherwise
    return None so callers fall back directly to dt.date.fromtimestamp()."""
    try:
        next_day = day + dt.timedelta(days=1)
        lo = dt.datetime.combine(day, dt.time.min).timestamp()
        hi = dt.datetime.combine(next_day, dt.time.min).timestamp()
        if hi - lo != 86400.0:
            return None
        off_lo = dt.datetime.fromtimestamp(lo).astimezone().utcoffset()
        off_mid = dt.datetime.fromtimestamp(lo + 43200.0).astimezone().utcoffset()
        off_hi = dt.datetime.fromtimestamp(hi).astimezone().utcoffset()
        off_prev = dt.datetime.fromtimestamp(lo - 1.0).astimezone().utcoffset()
        if not (off_lo == off_mid == off_hi == off_prev):
            return None
        if dt.date.fromtimestamp(lo) != day or dt.date.fromtimestamp(hi - 1.0) != day:
            return None
        return (lo, hi - 1.0, day)
    except (OSError, OverflowError, ValueError):
        return None


def _attribute_row_span_recent(
    span_start: float,
    span_end: float,
    row_first_day: dt.date,
    row_last_day: dt.date,
    total_int: int,
    recent_start: dt.date,
    today: dt.date,
    recent_bounds_info: tuple[
        tuple[tuple[dt.date, float, float, int, int, int, int], ...], int
    ] | None = None,
) -> list[tuple[dt.date, int, int]]:
    """Compute bounded fixed-point (SHARE_SCALE) proportional shares (nearest, floor)
    using exact integer arithmetic from IEEE-754 float binary ratios ONLY for days
    intersecting [recent_start, today] (R5 #2, R6 #2)."""
    if row_first_day == row_last_day or span_end <= span_start:
        if recent_start <= row_first_day <= today:
            exact = total_int * SHARE_SCALE
            return [(row_first_day, exact, exact)]
        return []

    win_first = row_first_day if row_first_day >= recent_start else recent_start
    win_last = row_last_day if row_last_day <= today else today
    if win_first > win_last:
        return []

    if recent_bounds_info is None:
        recent_bounds_info = _precompute_recent_bounds(recent_start, today)
    recent_bounds, max_bound_k = recent_bounds_info

    sn, sd = span_start.as_integer_ratio()
    en, ed = span_end.as_integer_ratio()
    sk = sd.bit_length() - 1
    ek = ed.bit_length() - 1
    common_k = sk if sk >= ek else ek
    if max_bound_k > common_k:
        common_k = max_bound_k

    start_i = sn << (common_k - sk)
    end_i = en << (common_k - ek)
    span_i = end_i - start_i
    if span_i <= 0:
        if recent_start <= row_first_day <= today:
            exact = total_int * SHARE_SCALE
            return [(row_first_day, exact, exact)]
        return []

    total_scaled = total_int * SHARE_SCALE
    out: list[tuple[dt.date, int, int]] = []
    prev_dur_s = -1
    prev_nearest = 0
    prev_q = 0
    for day, low_f, high_f, ln, lk, hn, hk in recent_bounds:
        if day < win_first:
            continue
        if day > win_last:
            break
        if high_f <= span_start:
            continue
        if low_f >= span_end:
            break
        if total_scaled <= 0:
            out.append((day, 0, 0))
            continue

        if span_start <= low_f and high_f <= span_end and lk == 0 and hk == 0:
            dur_s = hn - ln
            if dur_s == prev_dur_s:
                out.append((day, prev_nearest, prev_q))
                continue
            overlap_i = dur_s << common_k
            if overlap_i <= 0:
                continue
            q, r = divmod(overlap_i * total_scaled, span_i)
            two_r = r << 1
            if two_r > span_i:
                scaled_nearest = q + 1
            elif two_r < span_i:
                scaled_nearest = q
            else:
                scaled_nearest = q + (q & 1)
            if dur_s > 0:
                prev_dur_s = dur_s
                prev_nearest = scaled_nearest
                prev_q = q
            out.append((day, scaled_nearest, q))
            continue

        low_i = ln << (common_k - lk)
        high_i = hn << (common_k - hk)
        o_lo = start_i if start_i > low_i else low_i
        o_hi = end_i if end_i < high_i else high_i
        overlap_i = o_hi - o_lo
        if overlap_i <= 0:
            continue

        num = overlap_i * total_scaled
        q, r = divmod(num, span_i)
        two_r = r << 1
        if two_r > span_i:
            scaled_nearest = q + 1
        elif two_r < span_i:
            scaled_nearest = q
        else:
            scaled_nearest = q + (q & 1)
        out.append((day, scaled_nearest, q))
    return out


def _recent_days_in_span(first: dt.date, last: dt.date, recent_start: dt.date, today: dt.date) -> list[dt.date]:
    lo = max(first, recent_start)
    hi = min(last, today)
    if lo > hi:
        return []
    out: list[dt.date] = []
    d = lo
    one_day = dt.timedelta(days=1)
    while d <= hi:
        out.append(d)
        d += one_day
    return out


def _apply_span_fallback(
    stage: Accumulator,
    model: str,
    total_int: int,
    row_has_missing_component: bool,
    span_start: float,
    span_end: float,
    row_first_day: dt.date,
    row_last_day: dt.date,
    recent_start: dt.date,
    anchor_today: dt.date,
    recent_bounds_info: tuple[
        tuple[tuple[dt.date, float, float, int, int, int, int], ...], int
    ],
) -> None:
    """Attribute a dated token-bearing row via bounded span overlap without
    inflating activeDays across idle gaps or counting zero-token rows (#6.11)."""
    if total_int > 0:
        stage.add_active_interval(row_first_day, row_first_day)
        if row_last_day != row_first_day:
            stage.add_active_interval(row_last_day, row_last_day)
    for day, scaled_share, floor_share in _attribute_row_span_recent(
        span_start,
        span_end,
        row_first_day,
        row_last_day,
        total_int,
        recent_start,
        anchor_today,
        recent_bounds_info=recent_bounds_info,
    ):
        stage.days_with_observed_tokens.add(day)
        if row_has_missing_component:
            stage.days_with_missing_tokens.add(day)
        if scaled_share > 0 or floor_share > 0:
            stage.add_day(day, scaled_share, floor_scaled_tokens=floor_share)
            if day == anchor_today:
                stage.add_today_model(model, scaled_share, floor_scaled_tokens=floor_share)


def _scan_usage_source(
    conn: sqlite3.Connection,
    acc: Accumulator,
    stage: Accumulator,
    *,
    table: str,
    source_cols: set[str],
    legacy_sessions: bool,
    can_use_message_weights: bool,
    has_message_model_col: bool = False,
    anchor_today: dt.date,
    anchor_now: float,
    recent_start: dt.date,
    recent_bounds_info: tuple[
        tuple[tuple[dt.date, float, float, int, int, int, int], ...], int
    ],
    checkpoint_store: CheckpointStore | None = None,
    store_key: str = "",
) -> bool:
    """Stream usage rows sequentially without SQL ORDER BY (#6.2), aggregating
    all-time totals in-flight and buffering only multi-day rows overlapping
    [recent_start, anchor_today] (plus compact undated summaries) for
    message_day_weights() (#6.14, #6.11, #6.6, #6.3)."""
    if legacy_sessions:
        col_exprs = [
            "id AS session_id" if "id" in source_cols else "NULL AS session_id",
            "model" if "model" in source_cols else "NULL AS model",
            (
                "billing_provider"
                if "billing_provider" in source_cols
                else ("provider AS billing_provider" if "provider" in source_cols else "NULL AS billing_provider")
            ),
            "billing_mode" if "billing_mode" in source_cols else "NULL AS billing_mode",
            "input_tokens" if "input_tokens" in source_cols else "NULL AS input_tokens",
            "output_tokens" if "output_tokens" in source_cols else "NULL AS output_tokens",
            "cache_read_tokens" if "cache_read_tokens" in source_cols else "NULL AS cache_read_tokens",
            "cache_write_tokens" if "cache_write_tokens" in source_cols else "NULL AS cache_write_tokens",
            "reasoning_tokens" if "reasoning_tokens" in source_cols else "NULL AS reasoning_tokens",
            "estimated_cost_usd" if "estimated_cost_usd" in source_cols else "NULL AS estimated_cost_usd",
            "actual_cost_usd" if "actual_cost_usd" in source_cols else "NULL AS actual_cost_usd",
            "cost_status" if "cost_status" in source_cols else "NULL AS cost_status",
            "started_at AS first_seen" if "started_at" in source_cols else "NULL AS first_seen",
            "last_activity_at AS _last_act" if "last_activity_at" in source_cols else "NULL AS _last_act",
            "ended_at AS _ended_at" if "ended_at" in source_cols else "NULL AS _ended_at",
            "api_call_count" if "api_call_count" in source_cols else "NULL AS api_call_count",
            "task" if "task" in source_cols else "NULL AS task",
        ]
    else:
        fields = (
            "session_id",
            "model",
            "billing_provider",
            "billing_mode",
            "input_tokens",
            "output_tokens",
            "cache_read_tokens",
            "cache_write_tokens",
            "reasoning_tokens",
            "estimated_cost_usd",
            "actual_cost_usd",
            "cost_status",
            "first_seen",
            "last_seen",
            "api_call_count",
            "task",
        )
        col_exprs = [k if k in source_cols else "NULL AS " + k for k in fields]

    selection = ", ".join(col_exprs)
    has_token_cols = bool(
        source_cols
        & {"input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"}
    )
    has_reasoning_col = "reasoning_tokens" in source_cols
    has_cache_read_col = "cache_read_tokens" in source_cols
    has_cache_write_col = "cache_write_tokens" in source_cols

    sessions_needing_weights: dict[str, None] = {}
    sessions_capped = False

    def _need_session_weights(sid: str) -> bool:
        nonlocal sessions_capped
        if not sid:
            return False
        if sid in sessions_needing_weights:
            return True
        if len(sessions_needing_weights) < MAX_SESSION_IDS:
            sessions_needing_weights[sid] = None
            return True
        sessions_capped = True
        return False

    # Lightweight buffer ONLY for multi-day token rows overlapping [recent_start, anchor_today]
    # when `messages` is available to supply message_day_weights().
    buffered_multiday: list[
        tuple[str, str, str, int, bool, float, float, dt.date, dt.date]
    ] = []
    # Compact in-flight aggregation for undated rows (O(sessions * models), never buffers raw rows).
    pending_undated_tokens: dict[str, dict[tuple[str, str], int]] = {}
    pending_undated_observed_sessions: set[str] = set()
    pending_undated_missing_sessions: set[str] = set()

    # Optional local delta-checkpointing state (only active for session_model_usage with --checkpoint-db).
    cp_active = (
        not legacy_sessions
        and checkpoint_store is not None
        and not checkpoint_store.disabled
        and bool(store_key)
    )
    cp_baselines: dict[tuple[str, str, str], CheckpointBaseline] = {}
    cp_deltas: dict[tuple[str, str, str], dict[dt.date, int]] = {}
    cp_baseline_upserts: list[tuple[Any, ...]] = []
    cp_delta_upserts: list[tuple[Any, ...]] = []
    cp_delta_deletes: list[tuple[str, str, str, str]] = []
    seen_cp_keys: set[tuple[str, str, str]] = set()
    dup_cp_keys: set[tuple[str, str, str]] = set()
    today_str = day_string(anchor_today)
    if cp_active and checkpoint_store is not None:
        loaded = checkpoint_store.load_store(store_key, dt.date.fromtimestamp(anchor_now))
        if loaded is None:
            cp_active = False
        else:
            cp_baselines, cp_deltas = loaded

    seen = 0
    usage_capped = False
    error_context = "sessions legacy usage" if legacy_sessions else "session_model_usage"

    # Pre-unpacked recent-day tables + verified non-DST day brackets for the hot loop.
    recent_bounds, max_bound_k = recent_bounds_info
    n_recent = len(recent_bounds)
    rb_days = tuple(b[0] for b in recent_bounds)
    rb_low_f = tuple(b[1] for b in recent_bounds)
    rb_high_f = tuple(b[2] for b in recent_bounds)
    rb_ln = tuple(b[3] for b in recent_bounds)
    rb_lk = tuple(b[4] for b in recent_bounds)
    rb_hn = tuple(b[5] for b in recent_bounds)
    rb_hk = tuple(b[6] for b in recent_bounds)
    rb_dur_int = tuple((b[5] - b[3]) if (b[4] == 0 and b[6] == 0) else -1 for b in recent_bounds)
    today_idx = n_recent - 1
    recent_start_ord = recent_start.toordinal()
    recent_lo = rb_low_f[0] if n_recent else 0.0
    recent_hi_safe = (rb_high_f[-1] - 1.0) if n_recent else -1.0
    recent_uniform = n_recent > 0 and max_bound_k == 0
    for idx in range(n_recent):
        br = _verified_day_bracket(rb_days[idx])
        if (
            br is None
            or br[0] != recent_lo + idx * 86400.0
            or rb_low_f[idx] != br[0]
            or rb_high_f[idx] != br[0] + 86400.0
        ):
            recent_uniform = False
            break

    # Fixed 7-slot arrays (plus O(1) difference arrays for uniform interior days) flushed once after scan.
    recent_totals = [0] * n_recent
    recent_floors = [0] * n_recent
    recent_obs = [False] * n_recent
    recent_miss = [False] * n_recent
    recent_diff_tot = [0] * (n_recent + 1)
    recent_diff_flr = [0] * (n_recent + 1)
    recent_obs_diff = [0] * (n_recent + 1)
    recent_miss_diff = [0] * (n_recent + 1)
    today_total_scaled = 0
    today_total_floor = 0

    # Local bindings & bounded per-scan caches to eliminate per-row overhead.
    _clamp_token = clamp_token
    _finite_cost = finite_cost
    _clean_epoch = clean_epoch
    _clean_model_name = clean_model_name
    _add_cost = _add_bounded_cost
    _new_detail = new_detail_bucket
    _empty_bucket = empty_bucket
    _date_fromtimestamp = dt.date.fromtimestamp
    _is_valid_day = is_valid_calendar_day
    _max_valid_day = _date_fromtimestamp(anchor_now)
    _max_tok = MAX_TOKEN_VALUE
    _max_tracked = MAX_TRACKED_BUCKETS
    _share_scale = SHARE_SCALE
    _fast_epoch_hi = anchor_now if anchor_now <= 4102444800.0 else 4102444800.0

    stage_details = stage.details
    det_rows: int = stage_details["rows"]
    det_calls: int | None = stage_details["calls"]
    det_unk_calls: int = stage_details["unknownCallRows"]
    det_tokens: int | None = stage_details["tokens"]
    det_partial: bool = stage_details["partialTokens"]
    det_reas: int | None = stage_details["reasoning"]
    det_cr: int | None = stage_details["cacheRead"]
    det_cw: int | None = stage_details["cacheWrite"]
    det_est: float | None = stage_details["estimatedUsd"]
    det_act: float | None = stage_details["actualUsd"]
    det_status = stage_details["latestStatusRows"]
    tokens_by_model = stage.tokens_by_model
    model_missing = stage.model_missing_components
    task_details = stage.task_details
    provider_details = stage.provider_details
    provider_tokens = stage.provider_tokens
    provider_has_tokens = stage.provider_has_tokens
    provider_missing_tokens = stage.provider_missing_tokens
    provider_sub_tokens = stage.provider_sub_tokens
    today_by_model = stage.today_tokens_by_model
    today_by_model_floor = stage.today_tokens_by_model_floor
    stage_add_active = stage.add_active_interval

    # Bounded raw-string caches (str keys only so 1/1.0/True never collide; None kept separately).
    model_cache: dict[str, tuple[str, str, dict[str, int | None], set[str]]] = {}
    none_model_entry: tuple[str, str, dict[str, int | None], set[str]] | None = None
    task_cache: dict[str, tuple[str, dict[str, Any]]] = {}
    none_task_entry: tuple[str, dict[str, Any]] | None = None
    provider_cache: dict[str, tuple[str, dict[str, Any]]] = {}
    none_provider_entry: tuple[str, dict[str, Any]] | None = None

    # Deduplicate repeated single-day active dates in O(1) (bounded at 16,384 dates).
    seen_active_days: set[dt.date] = set()
    warned_missing_core = False
    warned_missing_opt = False

    # Verified last-repeated historical day bracket (promoted only after 2 consecutive misses on same day).
    cached_lo = 0.0
    cached_hi = -1.0
    cached_day: dt.date | None = None
    last_miss_day: dt.date | None = None

    cursor: sqlite3.Cursor | None = None
    try:
        cursor = conn.cursor()
        cursor.row_factory = None
        cursor.execute(
            f"SELECT {selection} FROM {table} LIMIT {MAX_USAGE_ROWS + 1}"
        )
        while True:
            batch = cursor.fetchmany(2048)
            if not batch:
                break
            for row in batch:
                seen += 1
                if seen > MAX_USAGE_ROWS:
                    usage_capped = True
                    seen = MAX_USAGE_ROWS
                    break

                if legacy_sessions:
                    (
                        sid_raw,
                        model_raw,
                        prov_raw,
                        mode_raw,
                        in_raw,
                        out_raw,
                        cr_raw,
                        cw_raw,
                        reas_raw,
                        est_raw,
                        act_raw,
                        status_raw,
                        first_raw,
                        last_act_raw,
                        ended_at_raw,
                        calls_raw,
                        task_raw,
                    ) = row
                else:
                    (
                        sid_raw,
                        model_raw,
                        prov_raw,
                        mode_raw,
                        in_raw,
                        out_raw,
                        cr_raw,
                        cw_raw,
                        reas_raw,
                        est_raw,
                        act_raw,
                        status_raw,
                        first_raw,
                        last_raw,
                        calls_raw,
                        task_raw,
                    ) = row

                # Resolve model name + (clean_m, target_bucket, missing_set) with bounded cache.
                if type(model_raw) is str:
                    m_entry = model_cache.get(model_raw)
                    if m_entry is not None:
                        b_model, clean_m, target_bucket, missing_set = m_entry
                    else:
                        clean_m = _clean_model_name(model_raw)
                        b_model = clean_m
                        if b_model not in tokens_by_model and len(tokens_by_model) >= _max_tracked:
                            b_model = "other"
                            stage.truncated = True
                            stage.add_warning("model_buckets_folded")
                        target_bucket = tokens_by_model.get(b_model)
                        if target_bucket is None:
                            target_bucket = _empty_bucket()
                            tokens_by_model[b_model] = target_bucket
                        missing_set = model_missing.get(b_model)
                        if missing_set is None:
                            missing_set = set()
                            model_missing[b_model] = missing_set
                        if len(model_cache) < _max_tracked:
                            model_cache[model_raw] = (b_model, clean_m, target_bucket, missing_set)
                elif model_raw is None:
                    if none_model_entry is not None:
                        b_model, clean_m, target_bucket, missing_set = none_model_entry
                    else:
                        clean_m = "unknown"
                        b_model = clean_m
                        if b_model not in tokens_by_model and len(tokens_by_model) >= _max_tracked:
                            b_model = "other"
                            stage.truncated = True
                            stage.add_warning("model_buckets_folded")
                        target_bucket = tokens_by_model.get(b_model)
                        if target_bucket is None:
                            target_bucket = _empty_bucket()
                            tokens_by_model[b_model] = target_bucket
                        missing_set = model_missing.get(b_model)
                        if missing_set is None:
                            missing_set = set()
                            model_missing[b_model] = missing_set
                        none_model_entry = (b_model, clean_m, target_bucket, missing_set)
                else:
                    clean_m = _clean_model_name(model_raw)
                    b_model = clean_m
                    if b_model not in tokens_by_model and len(tokens_by_model) >= _max_tracked:
                        b_model = "other"
                        stage.truncated = True
                        stage.add_warning("model_buckets_folded")
                    target_bucket = tokens_by_model.get(b_model)
                    if target_bucket is None:
                        target_bucket = _empty_bucket()
                        tokens_by_model[b_model] = target_bucket
                    missing_set = model_missing.get(b_model)
                    if missing_set is None:
                        missing_set = set()
                        model_missing[b_model] = missing_set

                # Fast-path integer token validation (exact fallback to clamp_token on edge types/ranges).
                if in_raw is None:
                    input_tokens = None
                elif type(in_raw) is int and 0 <= in_raw <= _max_tok:
                    input_tokens = in_raw
                else:
                    input_tokens = _clamp_token(in_raw, stage)

                if out_raw is None:
                    output_tokens = None
                elif type(out_raw) is int and 0 <= out_raw <= _max_tok:
                    output_tokens = out_raw
                else:
                    output_tokens = _clamp_token(out_raw, stage)

                if cr_raw is None:
                    cache_read = None
                elif type(cr_raw) is int and 0 <= cr_raw <= _max_tok:
                    cache_read = cr_raw
                else:
                    cache_read = _clamp_token(cr_raw, stage)

                if cw_raw is None:
                    cache_write = None
                elif type(cw_raw) is int and 0 <= cw_raw <= _max_tok:
                    cache_write = cw_raw
                else:
                    cache_write = _clamp_token(cw_raw, stage)

                if reas_raw is None:
                    reasoning_tokens = None
                elif type(reas_raw) is int and 0 <= reas_raw <= _max_tok:
                    reasoning_tokens = reas_raw
                else:
                    reasoning_tokens = _clamp_token(reas_raw, stage)

                if calls_raw is None:
                    parsed_calls = None
                elif type(calls_raw) is int and 0 <= calls_raw <= _max_tok:
                    parsed_calls = calls_raw
                else:
                    parsed_calls = _clamp_token(calls_raw, stage)

                # Fast-path finite cost validation (exact fallback to finite_cost on edge types/ranges).
                if est_raw is None:
                    parsed_est_cost = None
                elif type(est_raw) is float and 0.0 <= est_raw <= 1e12:
                    parsed_est_cost = est_raw
                elif type(est_raw) is int and 0 <= est_raw <= 1_000_000_000_000:
                    parsed_est_cost = float(est_raw)
                else:
                    parsed_est_cost = _finite_cost(est_raw, stage)

                if act_raw is None:
                    parsed_act_cost = None
                elif type(act_raw) is float and 0.0 <= act_raw <= 1e12:
                    parsed_act_cost = act_raw
                elif type(act_raw) is int and 0 <= act_raw <= 1_000_000_000_000:
                    parsed_act_cost = float(act_raw)
                else:
                    parsed_act_cost = _finite_cost(act_raw, stage)

                if (
                    input_tokens is not None
                    and output_tokens is not None
                    and cache_read is not None
                    and cache_write is not None
                ):
                    row_has_tokens = True
                    row_has_missing_component = False
                    total_int = input_tokens + output_tokens + cache_read + cache_write
                    stage.has_observed_tokens = True
                else:
                    row_has_tokens = (
                        input_tokens is not None
                        or output_tokens is not None
                        or cache_read is not None
                        or cache_write is not None
                    )
                    row_has_missing_component = True
                    total_int = (
                        (input_tokens or 0)
                        + (output_tokens or 0)
                        + (cache_read or 0)
                        + (cache_write or 0)
                    )
                    if row_has_tokens:
                        stage.has_observed_tokens = True

                if not warned_missing_core and (in_raw is None or out_raw is None):
                    stage.truncated = True
                    stage.add_warning("missing_core_tokens")
                    warned_missing_core = True
                if not warned_missing_opt and (cr_raw is None or cw_raw is None or reas_raw is None):
                    stage.add_warning("missing_optional_tokens")
                    warned_missing_opt = True

                # Direct model token bucket update (avoids per-row dict allocation + method call).
                if input_tokens is None:
                    missing_set.add("inputTokens")
                else:
                    prev_t = target_bucket["inputTokens"]
                    target_bucket["inputTokens"] = input_tokens if prev_t is None else prev_t + input_tokens
                if output_tokens is None:
                    missing_set.add("outputTokens")
                else:
                    prev_t = target_bucket["outputTokens"]
                    target_bucket["outputTokens"] = output_tokens if prev_t is None else prev_t + output_tokens
                if cache_read is None:
                    missing_set.add("cacheReadInputTokens")
                else:
                    prev_t = target_bucket["cacheReadInputTokens"]
                    target_bucket["cacheReadInputTokens"] = cache_read if prev_t is None else prev_t + cache_read
                if cache_write is None:
                    missing_set.add("cacheCreationInputTokens")
                else:
                    prev_t = target_bucket["cacheCreationInputTokens"]
                    target_bucket["cacheCreationInputTokens"] = cache_write if prev_t is None else prev_t + cache_write
                if reasoning_tokens is None:
                    missing_set.add("reasoningTokens")
                else:
                    prev_t = target_bucket["reasoningTokens"]
                    target_bucket["reasoningTokens"] = reasoning_tokens if prev_t is None else prev_t + reasoning_tokens

                # Resolve task detail bucket with bounded cache.
                if task_raw is None:
                    if none_task_entry is not None:
                        cp_task, task_bucket = none_task_entry
                    else:
                        cp_task = "unknown"
                        t_key = cp_task
                        if t_key not in task_details and len(task_details) >= _max_tracked:
                            t_key = "other"
                            stage.truncated = True
                            stage.add_warning("task_buckets_folded")
                        task_bucket = task_details.get(t_key)
                        if task_bucket is None:
                            task_bucket = _new_detail()
                            task_details[t_key] = task_bucket
                        none_task_entry = (cp_task, task_bucket)
                elif type(task_raw) is str:
                    t_entry = task_cache.get(task_raw)
                    if t_entry is not None:
                        cp_task, task_bucket = t_entry
                    else:
                        cp_task = _clean_model_name(task_raw or "ordinary")[:64].strip() or "unknown"
                        t_key = cp_task
                        if t_key not in task_details and len(task_details) >= _max_tracked:
                            t_key = "other"
                            stage.truncated = True
                            stage.add_warning("task_buckets_folded")
                        task_bucket = task_details.get(t_key)
                        if task_bucket is None:
                            task_bucket = _new_detail()
                            task_details[t_key] = task_bucket
                        if len(task_cache) < _max_tracked:
                            task_cache[task_raw] = (cp_task, task_bucket)
                else:
                    cp_task = _clean_model_name(task_raw or "ordinary")[:64].strip() or "unknown"
                    t_key = cp_task
                    if t_key not in task_details and len(task_details) >= _max_tracked:
                        t_key = "other"
                        stage.truncated = True
                        stage.add_warning("task_buckets_folded")
                    task_bucket = task_details.get(t_key)
                    if task_bucket is None:
                        task_bucket = _new_detail()
                        task_details[t_key] = task_bucket

                # Unified canonical provider key + detail bucket with bounded cache.
                if type(prov_raw) is str:
                    p_entry = provider_cache.get(prov_raw)
                    if p_entry is not None:
                        provider, prov_bucket = p_entry
                    else:
                        provider = stage.resolve_provider_key(prov_raw)
                        prov_bucket = provider_details.get(provider)
                        if prov_bucket is None:
                            prov_bucket = _new_detail()
                            provider_details[provider] = prov_bucket
                        if len(provider_cache) < _max_tracked:
                            provider_cache[prov_raw] = (provider, prov_bucket)
                elif prov_raw is None:
                    if none_provider_entry is not None:
                        provider, prov_bucket = none_provider_entry
                    else:
                        provider = stage.resolve_provider_key(None)
                        prov_bucket = provider_details.get(provider)
                        if prov_bucket is None:
                            prov_bucket = _new_detail()
                            provider_details[provider] = prov_bucket
                        none_provider_entry = (provider, prov_bucket)
                else:
                    provider = stage.resolve_provider_key(prov_raw)
                    prov_bucket = provider_details.get(provider)
                    if prov_bucket is None:
                        prov_bucket = _new_detail()
                        provider_details[provider] = prov_bucket

                # Shared detail update across totals, task, and provider buckets.
                add_est = parsed_est_cost is not None and (parsed_est_cost > 0 or status_raw == "estimated")
                add_act = parsed_act_cost is not None and (parsed_act_cost > 0 or status_raw == "actual")
                if status_raw == "estimated":
                    status_key = "estimated" if parsed_est_cost is not None else "unknown"
                elif status_raw == "actual":
                    status_key = "actual" if parsed_act_cost is not None else "unknown"
                elif status_raw == "included":
                    status_key = "included"
                else:
                    status_key = "unknown"

                # Update hoisted totals locals + task & provider detail buckets.
                det_rows += 1
                if parsed_calls is not None:
                    det_calls = parsed_calls if det_calls is None else det_calls + parsed_calls
                else:
                    det_unk_calls += 1
                if row_has_tokens:
                    det_tokens = total_int if det_tokens is None else det_tokens + total_int
                if row_has_missing_component:
                    det_partial = True
                if reasoning_tokens is not None:
                    det_reas = reasoning_tokens if det_reas is None else det_reas + reasoning_tokens
                if cache_read is not None:
                    det_cr = cache_read if det_cr is None else det_cr + cache_read
                if cache_write is not None:
                    det_cw = cache_write if det_cw is None else det_cw + cache_write
                if add_est:
                    new_usd = (0.0 if det_est is None else det_est) + parsed_est_cost
                    if new_usd <= 1e12:
                        det_est = new_usd
                    else:
                        det_est = _add_cost(det_est, parsed_est_cost, stage)
                if add_act:
                    new_usd = (0.0 if det_act is None else det_act) + parsed_act_cost
                    if new_usd <= 1e12:
                        det_act = new_usd
                    else:
                        det_act = _add_cost(det_act, parsed_act_cost, stage)
                det_status[status_key] += 1

                for db in (task_bucket, prov_bucket):
                    db["rows"] += 1
                    if parsed_calls is not None:
                        prev_c = db["calls"]
                        db["calls"] = parsed_calls if prev_c is None else prev_c + parsed_calls
                    else:
                        db["unknownCallRows"] += 1
                    if row_has_tokens:
                        prev_tk = db["tokens"]
                        db["tokens"] = total_int if prev_tk is None else prev_tk + total_int
                    if row_has_missing_component:
                        db["partialTokens"] = True
                    if reasoning_tokens is not None:
                        prev_r = db["reasoning"]
                        db["reasoning"] = reasoning_tokens if prev_r is None else prev_r + reasoning_tokens
                    if cache_read is not None:
                        prev_cr = db["cacheRead"]
                        db["cacheRead"] = cache_read if prev_cr is None else prev_cr + cache_read
                    if cache_write is not None:
                        prev_cw = db["cacheWrite"]
                        db["cacheWrite"] = cache_write if prev_cw is None else prev_cw + cache_write
                    if add_est:
                        prev_usd = db["estimatedUsd"]
                        new_usd = (0.0 if prev_usd is None else prev_usd) + parsed_est_cost
                        if new_usd <= 1e12:
                            db["estimatedUsd"] = new_usd
                        else:
                            db["estimatedUsd"] = _add_cost(prev_usd, parsed_est_cost, stage)
                    if add_act:
                        prev_usd = db["actualUsd"]
                        new_usd = (0.0 if prev_usd is None else prev_usd) + parsed_act_cost
                        if new_usd <= 1e12:
                            db["actualUsd"] = new_usd
                        else:
                            db["actualUsd"] = _add_cost(prev_usd, parsed_act_cost, stage)
                    db["latestStatusRows"][status_key] += 1

                if row_has_tokens:
                    provider_has_tokens.add(provider)
                    provider_tokens[provider] = provider_tokens.get(provider, 0) + total_int
                elif provider not in provider_tokens:
                    provider_tokens[provider] = 0
                if row_has_missing_component:
                    provider_missing_tokens.add(provider)
                if mode_raw == "subscription_included" and row_has_tokens:
                    provider_sub_tokens[provider] = provider_sub_tokens.get(provider, 0) + total_int

                # Resolve row timestamps with fast path for normal numeric epochs.
                if legacy_sessions:
                    if type(first_raw) is float and 0.0 <= first_raw <= _fast_epoch_hi:
                        first_seen = first_raw
                    elif type(first_raw) is int and 0 <= first_raw <= _fast_epoch_hi:
                        first_seen = float(first_raw)
                    elif first_raw is None:
                        first_seen = None
                    else:
                        first_seen = _clean_epoch(first_raw, anchor_now)
                        if first_seen is None:
                            stage.truncated = True
                            stage.add_warning("invalid_timestamp")
                    if first_seen is not None and first_seen < 86400.0:
                        if not _is_valid_day(_date_fromtimestamp(first_seen), _max_valid_day):
                            first_seen = None
                            stage.truncated = True
                            stage.add_warning("invalid_timestamp")
                    last_seen = None
                    for raw_ts in (last_act_raw, ended_at_raw):
                        if raw_ts is None:
                            continue
                        if type(raw_ts) is float and 0.0 <= raw_ts <= _fast_epoch_hi:
                            parsed_ts = raw_ts
                        elif type(raw_ts) is int and 0 <= raw_ts <= _fast_epoch_hi:
                            parsed_ts = float(raw_ts)
                        else:
                            parsed_ts = _clean_epoch(raw_ts, anchor_now)
                        if parsed_ts is not None and parsed_ts < 86400.0:
                            if not _is_valid_day(_date_fromtimestamp(parsed_ts), _max_valid_day):
                                parsed_ts = None
                        if parsed_ts is None:
                            stage.truncated = True
                            stage.add_warning("invalid_timestamp")
                        elif last_seen is None:
                            last_seen = parsed_ts
                    if last_seen is None:
                        last_seen = first_seen
                else:
                    if type(first_raw) is float and 0.0 <= first_raw <= _fast_epoch_hi:
                        first_seen = first_raw
                    elif type(first_raw) is int and 0 <= first_raw <= _fast_epoch_hi:
                        first_seen = float(first_raw)
                    elif first_raw is None:
                        first_seen = None
                    else:
                        first_seen = _clean_epoch(first_raw, anchor_now)
                    if first_seen is not None and first_seen < 86400.0:
                        if not _is_valid_day(_date_fromtimestamp(first_seen), _max_valid_day):
                            first_seen = None

                    if type(last_raw) is float and 0.0 <= last_raw <= _fast_epoch_hi:
                        last_seen = last_raw
                    elif type(last_raw) is int and 0 <= last_raw <= _fast_epoch_hi:
                        last_seen = float(last_raw)
                    elif last_raw is None:
                        last_seen = None
                    else:
                        last_seen = _clean_epoch(last_raw, anchor_now)
                    if last_seen is not None and last_seen < 86400.0:
                        if not _is_valid_day(_date_fromtimestamp(last_seen), _max_valid_day):
                            last_seen = None

                    if (first_raw is not None and first_seen is None) or (
                        last_raw is not None and last_seen is None
                    ):
                        stage.truncated = True
                        stage.add_warning("invalid_timestamp")

                span_start: float | None = None
                span_end: float | None = None
                row_first_day: dt.date | None = None
                row_last_day: dt.date | None = None
                first_recent_idx = -1
                last_recent_idx = -1
                if first_seen is not None and last_seen is not None:
                    span_start = first_seen
                    span_end = last_seen if last_seen >= first_seen else first_seen
                elif first_seen is not None:
                    span_start = span_end = first_seen
                elif last_seen is not None:
                    span_start = span_end = last_seen

                if span_start is not None:
                    if recent_uniform and recent_lo <= span_start < recent_hi_safe:
                        d_off = int((span_start - recent_lo) // 86400.0)
                        if 0 <= d_off < n_recent and rb_low_f[d_off] <= span_start < rb_high_f[d_off] - 1.0:
                            row_first_day = rb_days[d_off]
                            first_recent_idx = d_off
                        else:
                            row_first_day = _date_fromtimestamp(span_start)
                    elif cached_lo <= span_start < cached_hi:
                        row_first_day = cached_day
                    else:
                        row_first_day = _date_fromtimestamp(span_start)
                        if _is_valid_day(row_first_day, _max_valid_day):
                            if row_first_day == last_miss_day:
                                br = _verified_day_bracket(row_first_day)
                                if br is not None:
                                    cached_lo, cached_hi, cached_day = br
                            else:
                                last_miss_day = row_first_day

                    if span_end == span_start:
                        row_last_day = row_first_day
                        last_recent_idx = first_recent_idx
                    elif recent_uniform and recent_lo <= span_end < recent_hi_safe:
                        d_off = int((span_end - recent_lo) // 86400.0)
                        if 0 <= d_off < n_recent and rb_low_f[d_off] <= span_end < rb_high_f[d_off] - 1.0:
                            row_last_day = rb_days[d_off]
                            last_recent_idx = d_off
                        else:
                            row_last_day = _date_fromtimestamp(span_end)
                    elif cached_lo <= span_end < cached_hi:
                        row_last_day = cached_day
                    else:
                        row_last_day = _date_fromtimestamp(span_end)
                        if _is_valid_day(row_last_day, _max_valid_day):
                            if row_last_day == last_miss_day:
                                br = _verified_day_bracket(row_last_day)
                                if br is not None:
                                    cached_lo, cached_hi, cached_day = br
                            else:
                                last_miss_day = row_last_day

                    if row_first_day is not None and not _is_valid_day(row_first_day, _max_valid_day):
                        stage.truncated = True
                        stage.add_warning("invalid_timestamp")
                        row_first_day = None
                        first_recent_idx = -1
                    if row_last_day is not None and not _is_valid_day(row_last_day, _max_valid_day):
                        stage.truncated = True
                        stage.add_warning("invalid_timestamp")
                        row_last_day = None
                        last_recent_idx = -1
                    if row_first_day is None and row_last_day is not None:
                        row_first_day = row_last_day
                        first_recent_idx = last_recent_idx
                        span_start = span_end
                    elif row_last_day is None and row_first_day is not None:
                        row_last_day = row_first_day
                        last_recent_idx = first_recent_idx
                        span_end = span_start
                    elif row_first_day is None and row_last_day is None:
                        span_start = span_end = None

                cp_key: tuple[str, str, str] | None = None
                if cp_active:
                    cp_sid = sid_raw if type(sid_raw) is str else str(sid_raw or "")
                    if cp_sid:
                        cp_key = (cp_sid, clean_m, cp_task)
                        if cp_key in seen_cp_keys:
                            dup_cp_keys.add(cp_key)
                        else:
                            seen_cp_keys.add(cp_key)
                            cur_total = total_int if row_has_tokens else 0
                            prev = cp_baselines.get(cp_key)
                            if prev is None:
                                cp_baseline_upserts.append(
                                    (
                                        store_key,
                                        cp_sid,
                                        clean_m,
                                        cp_task,
                                        input_tokens,
                                        output_tokens,
                                        cache_read,
                                        cache_write,
                                        reasoning_tokens,
                                        cur_total,
                                        parsed_calls,
                                        parsed_est_cost,
                                        parsed_act_cost,
                                        anchor_now,
                                    )
                                )
                                # Only seed today's daily_deltas for strictly brand-new same-day-today
                                # rows (first_seen == last_seen == anchor_today). Pre-existing historical
                                # rows (earlier or multi-day) record baseline ONLY and never dump into today.
                                if (
                                    row_has_tokens
                                    and cur_total > 0
                                    and row_first_day == anchor_today
                                    and row_last_day == anchor_today
                                ):
                                    cp_delta_upserts.append(
                                        (
                                            store_key,
                                            cp_sid,
                                            clean_m,
                                            cp_task,
                                            today_str,
                                            cur_total,
                                            input_tokens or 0,
                                            output_tokens or 0,
                                            cache_read or 0,
                                            cache_write or 0,
                                            reasoning_tokens or 0,
                                            parsed_calls or 0,
                                            parsed_est_cost or 0.0,
                                            parsed_act_cost or 0.0,
                                            anchor_now,
                                        )
                                    )
                                    day_map = cp_deltas.get(cp_key)
                                    if day_map is None:
                                        day_map = {}
                                        cp_deltas[cp_key] = day_map
                                    day_map[anchor_today] = day_map.get(anchor_today, 0) + cur_total
                            else:
                                (
                                    p_in,
                                    p_out,
                                    p_cr,
                                    p_cw,
                                    p_reas,
                                    p_total,
                                    p_calls,
                                    p_est,
                                    p_act,
                                ) = prev
                                decreased = (
                                    cur_total < p_total
                                    or (input_tokens is not None and p_in is not None and input_tokens < p_in)
                                    or (output_tokens is not None and p_out is not None and output_tokens < p_out)
                                    or (cache_read is not None and p_cr is not None and cache_read < p_cr)
                                    or (cache_write is not None and p_cw is not None and cache_write < p_cw)
                                    or (reasoning_tokens is not None and p_reas is not None and reasoning_tokens < p_reas)
                                    or (parsed_calls is not None and p_calls is not None and parsed_calls < p_calls)
                                    or (parsed_est_cost is not None and p_est is not None and parsed_est_cost + 1e-9 < p_est)
                                    or (parsed_act_cost is not None and p_act is not None and parsed_act_cost + 1e-9 < p_act)
                                )
                                if decreased:
                                    cp_baseline_upserts.append(
                                        (
                                            store_key,
                                            cp_sid,
                                            clean_m,
                                            cp_task,
                                            input_tokens,
                                            output_tokens,
                                            cache_read,
                                            cache_write,
                                            reasoning_tokens,
                                            cur_total,
                                            parsed_calls,
                                            parsed_est_cost,
                                            parsed_act_cost,
                                            anchor_now,
                                        )
                                    )
                                    cp_delta_deletes.append((store_key, cp_sid, clean_m, cp_task))
                                    cp_deltas.pop(cp_key, None)
                                else:
                                    d_total = cur_total - p_total if cur_total > p_total else 0
                                    d_in = (input_tokens - (p_in or 0)) if (input_tokens is not None and input_tokens > (p_in or 0)) else 0
                                    d_out = (output_tokens - (p_out or 0)) if (output_tokens is not None and output_tokens > (p_out or 0)) else 0
                                    d_cr = (cache_read - (p_cr or 0)) if (cache_read is not None and cache_read > (p_cr or 0)) else 0
                                    d_cw = (cache_write - (p_cw or 0)) if (cache_write is not None and cache_write > (p_cw or 0)) else 0
                                    d_reas = (reasoning_tokens - (p_reas or 0)) if (reasoning_tokens is not None and reasoning_tokens > (p_reas or 0)) else 0
                                    d_calls = (parsed_calls - (p_calls or 0)) if (parsed_calls is not None and parsed_calls > (p_calls or 0)) else 0
                                    d_est = (parsed_est_cost - (p_est or 0.0)) if (parsed_est_cost is not None and parsed_est_cost > (p_est or 0.0) + 1e-12) else 0.0
                                    d_act = (parsed_act_cost - (p_act or 0.0)) if (parsed_act_cost is not None and parsed_act_cost > (p_act or 0.0) + 1e-12) else 0.0
                                    if (
                                        d_total > 0
                                        or d_in > 0
                                        or d_out > 0
                                        or d_cr > 0
                                        or d_cw > 0
                                        or d_reas > 0
                                        or d_calls > 0
                                        or d_est > 0.0
                                        or d_act > 0.0
                                    ):
                                        cp_baseline_upserts.append(
                                            (
                                                store_key,
                                                cp_sid,
                                                clean_m,
                                                cp_task,
                                                input_tokens,
                                                output_tokens,
                                                cache_read,
                                                cache_write,
                                                reasoning_tokens,
                                                cur_total,
                                                parsed_calls,
                                                parsed_est_cost,
                                                parsed_act_cost,
                                                anchor_now,
                                            )
                                        )
                                        cp_delta_upserts.append(
                                            (
                                                store_key,
                                                cp_sid,
                                                clean_m,
                                                cp_task,
                                                today_str,
                                                d_total,
                                                d_in,
                                                d_out,
                                                d_cr,
                                                d_cw,
                                                d_reas,
                                                d_calls,
                                                d_est,
                                                d_act,
                                                anchor_now,
                                            )
                                        )
                                        if d_total > 0:
                                            day_map = cp_deltas.get(cp_key)
                                            if day_map is None:
                                                day_map = {}
                                                cp_deltas[cp_key] = day_map
                                            day_map[anchor_today] = day_map.get(anchor_today, 0) + d_total

                if not row_has_tokens:
                    # Cost-only / missing-token row (including reasoning-only with NULL core/cache):
                    # track per-day missing token coverage without fabricating zero tokens or
                    # inflating activeDays (#6.11, R3 #3).
                    if row_first_day is not None and row_last_day is not None:
                        for d in _recent_days_in_span(row_first_day, row_last_day, recent_start, anchor_today):
                            stage.days_with_missing_tokens.add(d)
                    elif (
                        can_use_message_weights
                        and (session := (sid_raw if type(sid_raw) is str else str(sid_raw or "")))
                        and _need_session_weights(session)
                    ):
                        pending_undated_missing_sessions.add(session)
                    else:
                        stage.truncated = True
                        stage.add_warning("invalid_timestamp")
                    continue

                if row_first_day is not None and row_last_day is not None:
                    if row_first_day == row_last_day:
                        # Single-day row: 100% on that day — skip message_day_weights() (#6.14).
                        if total_int > 0 and row_first_day not in seen_active_days:
                            if len(seen_active_days) < 16384:
                                seen_active_days.add(row_first_day)
                            stage_add_active(row_first_day, row_first_day)
                        if first_recent_idx >= 0:
                            idx = first_recent_idx
                            recent_obs[idx] = True
                            if row_has_missing_component:
                                recent_miss[idx] = True
                            if total_int > 0:
                                exact = total_int * _share_scale
                                recent_totals[idx] += exact
                                recent_floors[idx] += exact
                                if idx == today_idx:
                                    today_by_model[b_model] = today_by_model.get(b_model, 0) + exact
                                    today_by_model_floor[b_model] = today_by_model_floor.get(b_model, 0) + exact
                                    today_total_scaled += exact
                                    today_total_floor += exact
                        elif recent_start <= row_first_day <= anchor_today:
                            idx = row_first_day.toordinal() - recent_start_ord
                            recent_obs[idx] = True
                            if row_has_missing_component:
                                recent_miss[idx] = True
                            if total_int > 0:
                                exact = total_int * _share_scale
                                recent_totals[idx] += exact
                                recent_floors[idx] += exact
                                if idx == today_idx:
                                    today_by_model[b_model] = today_by_model.get(b_model, 0) + exact
                                    today_by_model_floor[b_model] = today_by_model_floor.get(b_model, 0) + exact
                                    today_total_scaled += exact
                                    today_total_floor += exact
                    elif row_last_day < recent_start or row_first_day > anchor_today:
                        # Multi-day row completely outside recent 7-day window: cannot affect
                        # today or recentDays; record only observed boundary days when total > 0 (#6.11, #6.14).
                        if total_int > 0:
                            if row_first_day not in seen_active_days:
                                if len(seen_active_days) < 16384:
                                    seen_active_days.add(row_first_day)
                                stage_add_active(row_first_day, row_first_day)
                            if row_last_day not in seen_active_days:
                                if len(seen_active_days) < 16384:
                                    seen_active_days.add(row_last_day)
                                stage_add_active(row_last_day, row_last_day)
                    else:
                        # Multi-day row overlapping [recent_start, anchor_today].
                        # Apply exact recorded local delta checkpoints FIRST when available and consistent,
                        # and fall back to message weights / span ONLY for any unobserved remainder.
                        attr_total = total_int
                        if cp_active and cp_key is not None and cp_key not in dup_cp_keys and total_int > 0:
                            recorded_map = cp_deltas.get(cp_key)
                            if recorded_map:
                                recorded_sum = sum(recorded_map.values())
                                if 0 < recorded_sum <= total_int:
                                    stage.checkpoint_multiday_used += 1
                                    for d_day, d_tok in recorded_map.items():
                                        if d_day not in seen_active_days:
                                            if len(seen_active_days) < 16384:
                                                seen_active_days.add(d_day)
                                            stage_add_active(d_day, d_day)
                                        if recent_start <= d_day <= anchor_today:
                                            d_idx = d_day.toordinal() - recent_start_ord
                                            recent_obs[d_idx] = True
                                            if row_has_missing_component:
                                                recent_miss[d_idx] = True
                                            exact = d_tok * _share_scale
                                            recent_totals[d_idx] += exact
                                            recent_floors[d_idx] += exact
                                            if d_idx == today_idx:
                                                today_by_model[b_model] = today_by_model.get(b_model, 0) + exact
                                                today_by_model_floor[b_model] = today_by_model_floor.get(b_model, 0) + exact
                                                today_total_scaled += exact
                                                today_total_floor += exact
                                    attr_total = total_int - recorded_sum
                                    if attr_total == 0:
                                        continue
                                    stage.checkpoint_multiday_fallback += 1
                                else:
                                    stage.checkpoint_multiday_fallback += 1
                            else:
                                stage.checkpoint_multiday_fallback += 1

                        if (
                            can_use_message_weights
                            and (session := (sid_raw if type(sid_raw) is str else str(sid_raw or "")))
                            and _need_session_weights(session)
                        ):
                            # Defer unobserved remainder to message_day_weights().
                            buffered_multiday.append(
                                (
                                    session,
                                    b_model,
                                    clean_m,
                                    attr_total,
                                    row_has_missing_component,
                                    span_start,
                                    span_end,
                                    row_first_day,
                                    row_last_day,
                                )
                            )
                        else:
                            # Inlined span fallback directly into fixed recent-day arrays (exact IEEE-754 binary ratio).
                            if attr_total > 0:
                                if row_first_day not in seen_active_days:
                                    if len(seen_active_days) < 16384:
                                        seen_active_days.add(row_first_day)
                                    stage_add_active(row_first_day, row_first_day)
                                if row_last_day not in seen_active_days:
                                    if len(seen_active_days) < 16384:
                                        seen_active_days.add(row_last_day)
                                    stage_add_active(row_last_day, row_last_day)

                            if span_end <= span_start:
                                if recent_start <= row_first_day <= anchor_today:
                                    idx = row_first_day.toordinal() - recent_start_ord
                                    recent_obs[idx] = True
                                    if row_has_missing_component:
                                        recent_miss[idx] = True
                                    if attr_total > 0:
                                        exact = attr_total * _share_scale
                                        recent_totals[idx] += exact
                                        recent_floors[idx] += exact
                                        if idx == today_idx:
                                            today_by_model[b_model] = today_by_model.get(b_model, 0) + exact
                                            today_by_model_floor[b_model] = today_by_model_floor.get(b_model, 0) + exact
                                            today_total_scaled += exact
                                            today_total_floor += exact
                            else:
                                sn, sd = span_start.as_integer_ratio()
                                en, ed = span_end.as_integer_ratio()
                                sk = sd.bit_length() - 1
                                ek = ed.bit_length() - 1
                                common_k = sk if sk >= ek else ek
                                if max_bound_k > common_k:
                                    common_k = max_bound_k

                                start_i = sn << (common_k - sk)
                                end_i = en << (common_k - ek)
                                span_i = end_i - start_i
                                if span_i <= 0:
                                    if recent_start <= row_first_day <= anchor_today:
                                        idx = row_first_day.toordinal() - recent_start_ord
                                        recent_obs[idx] = True
                                        if row_has_missing_component:
                                            recent_miss[idx] = True
                                        if attr_total > 0:
                                            exact = attr_total * _share_scale
                                            recent_totals[idx] += exact
                                            recent_floors[idx] += exact
                                            if idx == today_idx:
                                                today_by_model[b_model] = today_by_model.get(b_model, 0) + exact
                                                today_by_model_floor[b_model] = today_by_model_floor.get(b_model, 0) + exact
                                                today_total_scaled += exact
                                                today_total_floor += exact
                                else:
                                    i_lo = first_recent_idx if first_recent_idx >= 0 else (row_first_day.toordinal() - recent_start_ord)
                                    if i_lo < 0:
                                        i_lo = 0
                                    i_hi = last_recent_idx if last_recent_idx >= 0 else (row_last_day.toordinal() - recent_start_ord)
                                    if i_hi >= n_recent:
                                        i_hi = n_recent - 1

                                    total_scaled = attr_total * _share_scale
                                    if (
                                        recent_uniform
                                        and total_scaled > 0
                                        and i_lo < i_hi
                                        and span_start < rb_high_f[i_lo]
                                        and span_end > rb_low_f[i_hi]
                                    ):
                                        # Fast O(1) path for uniform 86400s recent days:
                                        # boundary day i_lo + O(1) difference-array range (i_lo+1..i_hi-1) + boundary day i_hi.
                                        low_i = rb_ln[i_lo] << common_k
                                        high_i = rb_hn[i_lo] << common_k
                                        o_lo = start_i if start_i > low_i else low_i
                                        q, r = divmod((high_i - o_lo) * total_scaled, span_i)
                                        two_r = r << 1
                                        scaled_nearest = (
                                            q + 1 if two_r > span_i else (q if two_r < span_i else q + (q & 1))
                                        )
                                        recent_obs[i_lo] = True
                                        if row_has_missing_component:
                                            recent_miss[i_lo] = True
                                        if scaled_nearest > 0:
                                            recent_totals[i_lo] += scaled_nearest
                                        if q > 0:
                                            recent_floors[i_lo] += q

                                        mid_lo = i_lo + 1
                                        if mid_lo < i_hi:
                                            q, r = divmod((86400 << common_k) * total_scaled, span_i)
                                            two_r = r << 1
                                            scaled_nearest = (
                                                q + 1 if two_r > span_i else (q if two_r < span_i else q + (q & 1))
                                            )
                                            recent_obs_diff[mid_lo] += 1
                                            recent_obs_diff[i_hi] -= 1
                                            if row_has_missing_component:
                                                recent_miss_diff[mid_lo] += 1
                                                recent_miss_diff[i_hi] -= 1
                                            if scaled_nearest > 0:
                                                recent_diff_tot[mid_lo] += scaled_nearest
                                                recent_diff_tot[i_hi] -= scaled_nearest
                                            if q > 0:
                                                recent_diff_flr[mid_lo] += q
                                                recent_diff_flr[i_hi] -= q

                                        low_i = rb_ln[i_hi] << common_k
                                        high_i = rb_hn[i_hi] << common_k
                                        o_hi = end_i if end_i < high_i else high_i
                                        q, r = divmod((o_hi - low_i) * total_scaled, span_i)
                                        two_r = r << 1
                                        scaled_nearest = (
                                            q + 1 if two_r > span_i else (q if two_r < span_i else q + (q & 1))
                                        )
                                        recent_obs[i_hi] = True
                                        if row_has_missing_component:
                                            recent_miss[i_hi] = True
                                        if scaled_nearest > 0:
                                            recent_totals[i_hi] += scaled_nearest
                                        if q > 0:
                                            recent_floors[i_hi] += q
                                        if i_hi == today_idx:
                                            if scaled_nearest > 0:
                                                today_by_model[b_model] = today_by_model.get(b_model, 0) + scaled_nearest
                                                today_total_scaled += scaled_nearest
                                            if q > 0:
                                                today_by_model_floor[b_model] = today_by_model_floor.get(b_model, 0) + q
                                                today_total_floor += q
                                    else:
                                        prev_dur_s = -1
                                        prev_nearest = 0
                                        prev_q = 0
                                        for idx in range(i_lo, i_hi + 1):
                                            low_f = rb_low_f[idx]
                                            high_f = rb_high_f[idx]
                                            if high_f <= span_start:
                                                continue
                                            if low_f >= span_end:
                                                break
                                            if total_scaled <= 0:
                                                recent_obs[idx] = True
                                                if row_has_missing_component:
                                                    recent_miss[idx] = True
                                                continue

                                            if span_start <= low_f and high_f <= span_end:
                                                dur_s = rb_dur_int[idx]
                                                if dur_s == prev_dur_s:
                                                    scaled_nearest = prev_nearest
                                                    q = prev_q
                                                else:
                                                    if dur_s > 0:
                                                        overlap_i = dur_s << common_k
                                                    else:
                                                        overlap_i = (
                                                            (rb_hn[idx] << (common_k - rb_hk[idx]))
                                                            - (rb_ln[idx] << (common_k - rb_lk[idx]))
                                                        )
                                                    if overlap_i <= 0:
                                                        continue
                                                    q, r = divmod(overlap_i * total_scaled, span_i)
                                                    two_r = r << 1
                                                    if two_r > span_i:
                                                        scaled_nearest = q + 1
                                                    elif two_r < span_i:
                                                        scaled_nearest = q
                                                    else:
                                                        scaled_nearest = q + (q & 1)
                                                    if dur_s > 0:
                                                        prev_dur_s = dur_s
                                                        prev_nearest = scaled_nearest
                                                        prev_q = q
                                            else:
                                                low_i = rb_ln[idx] << (common_k - rb_lk[idx])
                                                high_i = rb_hn[idx] << (common_k - rb_hk[idx])
                                                o_lo = start_i if start_i > low_i else low_i
                                                o_hi = end_i if end_i < high_i else high_i
                                                overlap_i = o_hi - o_lo
                                                if overlap_i <= 0:
                                                    continue
                                                q, r = divmod(overlap_i * total_scaled, span_i)
                                                two_r = r << 1
                                                if two_r > span_i:
                                                    scaled_nearest = q + 1
                                                elif two_r < span_i:
                                                    scaled_nearest = q
                                                else:
                                                    scaled_nearest = q + (q & 1)

                                            recent_obs[idx] = True
                                            if row_has_missing_component:
                                                recent_miss[idx] = True
                                            if scaled_nearest > 0:
                                                recent_totals[idx] += scaled_nearest
                                            if q > 0:
                                                recent_floors[idx] += q
                                            if idx == today_idx:
                                                if scaled_nearest > 0:
                                                    today_by_model[b_model] = today_by_model.get(b_model, 0) + scaled_nearest
                                                    today_total_scaled += scaled_nearest
                                                if q > 0:
                                                    today_by_model_floor[b_model] = today_by_model_floor.get(b_model, 0) + q
                                                    today_total_floor += q
                elif (
                    can_use_message_weights
                    and (session := (sid_raw if type(sid_raw) is str else str(sid_raw or "")))
                    and _need_session_weights(session)
                ):
                    # Undated row: aggregate in-flight by (session, b_model) and resolve after message_day_weights().
                    pending_undated_observed_sessions.add(session)
                    if row_has_missing_component:
                        pending_undated_missing_sessions.add(session)
                    if total_int > 0:
                        model_map = pending_undated_tokens.get(session)
                        if model_map is None:
                            model_map = {}
                            pending_undated_tokens[session] = model_map
                        m_pair = (b_model, clean_m)
                        model_map[m_pair] = model_map.get(m_pair, 0) + total_int
                else:
                    # Undated usage row with no message-day evidence (or session cap reached):
                    # retain in historical totals only and mark daily coverage incomplete.
                    stage.truncated = True
                    stage.add_warning("invalid_timestamp")
            if usage_capped:
                break
    except sqlite3.Error as error:
        _record_sqlite_error(acc, error, error_context)
        return False
    finally:
        if cursor is not None:
            try:
                cursor.close()
            except sqlite3.Error:
                pass

    # Flush hoisted totals and fixed recent-day arrays into `stage` once after streaming scan.
    stage_details["rows"] = det_rows
    stage_details["calls"] = det_calls
    stage_details["unknownCallRows"] = det_unk_calls
    stage_details["tokens"] = det_tokens
    stage_details["partialTokens"] = det_partial
    stage_details["reasoning"] = det_reas
    stage_details["cacheRead"] = det_cr
    stage_details["cacheWrite"] = det_cw
    stage_details["estimatedUsd"] = det_est
    stage_details["actualUsd"] = det_act

    run_tot = 0
    run_flr = 0
    run_obs = 0
    run_miss = 0
    for idx in range(n_recent):
        run_tot += recent_diff_tot[idx]
        run_flr += recent_diff_flr[idx]
        run_obs += recent_obs_diff[idx]
        run_miss += recent_miss_diff[idx]
        d = rb_days[idx]
        if recent_obs[idx] or run_obs > 0:
            stage.days_with_observed_tokens.add(d)
        if recent_miss[idx] or run_miss > 0:
            stage.days_with_missing_tokens.add(d)
        rt = recent_totals[idx] + run_tot
        if rt > 0:
            stage.tokens_by_day[d] = stage.tokens_by_day.get(d, 0) + rt
        rf = recent_floors[idx] + run_flr
        if rf > 0:
            stage.tokens_by_day_floor[d] = stage.tokens_by_day_floor.get(d, 0) + rf
    stage.today_total_tokens_scaled += today_total_scaled
    stage.today_total_tokens_floor_scaled += today_total_floor

    if usage_capped or sessions_capped:
        stage.truncated = True
        stage.add_warning("usage_rows_capped")
    stage.has_usage_section = True
    stage.usage_rows += seen
    stage.days_scanned += 1
    if has_token_cols and seen == 0:
        # Genuine observed empty usage table with token schema columns.
        stage.has_observed_tokens = True
        if stage.details["tokens"] is None:
            stage.details["tokens"] = 0

    # Resolve deferred multi-day overlapping rows and undated rows via message_day_weights().
    model_weights_by_session: dict[tuple[str, str], dict[dt.date, int]] = {}
    if can_use_message_weights and sessions_needing_weights:
        if has_message_model_col:
            weights_by_session = message_day_weights(
                conn,
                list(sessions_needing_weights),
                stage,
                now_epoch=anchor_now,
                model_weights_out=model_weights_by_session,
            )
        else:
            weights_by_session = message_day_weights(
                conn,
                list(sessions_needing_weights),
                stage,
                now_epoch=anchor_now,
            )
    else:
        weights_by_session = {}

    def _build_weight_index(
        day_map: dict[dt.date, int],
    ) -> tuple[list[dt.date], list[int], list[tuple[dt.date, int]]] | None:
        items = sorted((d, c) for d, c in day_map.items() if c > 0)
        if not items:
            return None
        s_days = [d for d, _ in items]
        prefix = [0]
        for _, c in items:
            prefix.append(prefix[-1] + c)
        recent_items = [(d, c) for d, c in items if recent_start <= d <= anchor_today]
        return (s_days, prefix, recent_items)

    session_weight_index: dict[
        str, tuple[list[dt.date], list[int], list[tuple[dt.date, int]]]
    ] = {}
    for sid, day_map in weights_by_session.items():
        built = _build_weight_index(day_map)
        if built is not None:
            session_weight_index[sid] = built

    model_weight_index: dict[
        tuple[str, str], tuple[list[dt.date], list[int], list[tuple[dt.date, int]]]
    ] = {}
    for key, day_map in model_weights_by_session.items():
        built = _build_weight_index(day_map)
        if built is not None:
            model_weight_index[key] = built

    session_active_spans: dict[str, list[tuple[int, int]]] = {}
    model_active_spans: dict[tuple[str, str], list[tuple[int, int]]] = {}

    for (
        session,
        model,
        clean_m_row,
        total_int,
        row_has_missing_component,
        span_start,
        span_end,
        row_first_day,
        row_last_day,
    ) in buffered_multiday:
        # Prefer per-(session_id, model) assistant-message weights when non-empty in range;
        # otherwise fall back to session-wide assistant-message weights. Any usable assistant
        # messages inside [row_first_day, row_last_day] are used (even if one boundary day
        # lacks an assistant reply, e.g. 23:59 -> 00:01) rather than smearing uniformly.
        chosen_idx: tuple[list[dt.date], list[int], list[tuple[dt.date, int]]] | None = None
        chosen_model_key: tuple[str, str] | None = None
        lo = hi = weight_total = 0

        m_key = (session, clean_m_row)
        m_idx = model_weight_index.get(m_key)
        if m_idx is not None:
            m_days, m_prefix, _ = m_idx
            m_lo = bisect.bisect_left(m_days, row_first_day)
            m_hi = bisect.bisect_right(m_days, row_last_day)
            m_wt = m_prefix[m_hi] - m_prefix[m_lo]
            if m_lo < m_hi and m_wt > 0:
                chosen_idx = m_idx
                chosen_model_key = m_key
                lo, hi, weight_total = m_lo, m_hi, m_wt

        if chosen_idx is None:
            s_idx = session_weight_index.get(session)
            if s_idx is not None:
                s_days, s_prefix, _ = s_idx
                s_lo = bisect.bisect_left(s_days, row_first_day)
                s_hi = bisect.bisect_right(s_days, row_last_day)
                s_wt = s_prefix[s_hi] - s_prefix[s_lo]
                if s_lo < s_hi and s_wt > 0:
                    chosen_idx = s_idx
                    lo, hi, weight_total = s_lo, s_hi, s_wt

        if chosen_idx is not None:
            _, _, recent_items = chosen_idx
            if total_int > 0:
                if chosen_model_key is not None:
                    model_active_spans.setdefault(chosen_model_key, []).append((lo, hi))
                else:
                    session_active_spans.setdefault(session, []).append((lo, hi))
            single_day = (hi - lo == 1)
            for d, count in recent_items:
                if row_first_day <= d <= row_last_day:
                    stage.days_with_observed_tokens.add(d)
                    if row_has_missing_component:
                        stage.days_with_missing_tokens.add(d)
                    if total_int > 0:
                        if single_day:
                            scaled_share = total_int * SHARE_SCALE
                            floor_share = scaled_share
                        else:
                            num = total_int * count * SHARE_SCALE
                            scaled_share = (num + weight_total // 2) // weight_total
                            floor_share = num // weight_total
                        stage.add_day(
                            d,
                            scaled_share,
                            keep_daily_total=True,
                            floor_scaled_tokens=floor_share,
                        )
                        if d == anchor_today:
                            stage.add_today_model(model, scaled_share, floor_scaled_tokens=floor_share)
            continue
        _apply_span_fallback(
            stage,
            model,
            total_int,
            row_has_missing_component,
            span_start,
            span_end,
            row_first_day,
            row_last_day,
            recent_start,
            anchor_today,
            recent_bounds_info,
        )

    # Post-loop deterministic O(G) apportionment for aggregated undated rows (R3 #2, R4 #2).
    for session in sorted(pending_undated_observed_sessions):
        idx = session_weight_index.get(session)
        if idx is None:
            stage.truncated = True
            stage.add_warning("invalid_timestamp")
            continue
        s_days, prefix, recent_items = idx
        for d, _ in recent_items:
            stage.days_with_observed_tokens.add(d)
        model_totals = pending_undated_tokens.get(session)
        if model_totals:
            for (model_name, clean_m_row), summed_total in sorted(model_totals.items()):
                if summed_total <= 0:
                    continue
                m_key = (session, clean_m_row)
                m_idx = model_weight_index.get(m_key)
                if m_idx is not None:
                    u_days, u_prefix, u_recent = m_idx
                    model_active_spans.setdefault(m_key, []).append((0, len(u_days)))
                else:
                    u_days, u_prefix, u_recent = s_days, prefix, recent_items
                    session_active_spans.setdefault(session, []).append((0, len(u_days)))
                weight_total = u_prefix[-1]
                single_day = (len(u_days) == 1)
                for d, count in u_recent:
                    if single_day:
                        scaled_share = summed_total * SHARE_SCALE
                        floor_share = scaled_share
                    else:
                        num = summed_total * count * SHARE_SCALE
                        scaled_share = (num + weight_total // 2) // weight_total
                        floor_share = num // weight_total
                    stage.add_day(
                        d,
                        scaled_share,
                        keep_daily_total=True,
                        floor_scaled_tokens=floor_share,
                    )
                    if d == anchor_today:
                        stage.add_today_model(model_name, scaled_share, floor_scaled_tokens=floor_share)

    for session in pending_undated_missing_sessions:
        idx = session_weight_index.get(session)
        if idx is None:
            stage.truncated = True
            stage.add_warning("invalid_timestamp")
            continue
        _, _, recent_items = idx
        for d, _ in recent_items:
            stage.days_with_missing_tokens.add(d)

    # Emit deduplicated active dates per session / (session, model) in O(G) total time (R7 #1).
    for session, spans in session_active_spans.items():
        s_days = session_weight_index[session][0]
        for lo, hi in _merge_index_ranges(spans):
            for i in range(lo, hi):
                stage.add_active_interval(s_days[i], s_days[i])
    for m_key, spans in model_active_spans.items():
        m_days = model_weight_index[m_key][0]
        for lo, hi in _merge_index_ranges(spans):
            for i in range(lo, hi):
                stage.add_active_interval(m_days[i], m_days[i])

    # Commit local delta checkpoints cleanly (fail-safe: never aborts usage collection).
    if cp_active and checkpoint_store is not None:
        prune_before = day_string(anchor_today - dt.timedelta(days=CHECKPOINT_RETENTION_DAYS))
        checkpoint_store.commit_updates(
            cp_baseline_upserts,
            cp_delta_upserts,
            cp_delta_deletes,
            prune_before_day=prune_before,
        )

    return True


def scan_store(
    conn: sqlite3.Connection,
    acc: Accumulator,
    today: dt.date | None = None,
    now_epoch: float | None = None,
    *,
    checkpoint_store: CheckpointStore | None = None,
    store_key: str = "",
) -> bool:
    """Scan one SQLite store inside a single read-only transaction snapshot.

    Stages all per-store mutations into an isolated Accumulator before merging
    into `acc`, queries `session_model_usage` (or legacy `sessions` token columns
    when `session_model_usage` does not exist) BEFORE expensive `messages` prompt
    counts so large message tables cannot starve token/cost collection under the
    shared 5M VM-op budget, and returns True only if at least one recognized
    Hermes section completed cleanly.
    """
    anchor_today = today if today is not None else dt.date.today()
    anchor_now = now_epoch if now_epoch is not None else dt.datetime.now().timestamp()
    max_valid_day = dt.date.fromtimestamp(anchor_now)
    today_start = day_start_epoch(anchor_today)
    tomorrow_start = day_start_epoch(anchor_today + dt.timedelta(days=1))
    recent_start = anchor_today - dt.timedelta(days=WEEK_DAYS - 1)
    recent_bounds_info = _precompute_recent_bounds(recent_start, anchor_today)

    stage = Accumulator()
    recognized_any = False

    _register_sql_helpers(conn)
    _register_day_window(conn, anchor_now, today_start, tomorrow_start)
    try:
        conn.execute("BEGIN")
    except sqlite3.Error as error:
        _record_sqlite_error(acc, error, "begin transaction")
        if "interrupted" not in str(error).lower():
            acc.add_warning("store_unreadable")
        return False

    try:
        try:
            has_sessions = has_table(conn, "sessions")
            has_messages = has_table(conn, "messages")
            has_usage = has_table(conn, "session_model_usage")

            session_columns = columns(conn, "sessions") if has_sessions else set()
            message_columns = columns(conn, "messages") if has_messages else set()
            usage_columns = columns(conn, "session_model_usage") if has_usage else set()
        except sqlite3.Error as error:
            _record_sqlite_error(acc, error, "store schema")
            if "interrupted" not in str(error).lower():
                acc.add_warning("store_unreadable")
            return False

        sessions_recognized = has_sessions and bool(
            session_columns & {"id", "started_at", "ended_at", "last_activity_at"}
        )
        messages_recognized = has_messages and {"role", "timestamp"}.issubset(message_columns)
        can_use_message_weights = has_messages and {"session_id", "role", "timestamp"}.issubset(
            message_columns
        )
        usage_recognized = has_usage and bool(
            usage_columns
            & {
                "model",
                "input_tokens",
                "output_tokens",
                "cache_read_tokens",
                "cache_write_tokens",
                "reasoning_tokens",
                "estimated_cost_usd",
                "actual_cost_usd",
                "api_call_count",
            }
        )
        legacy_sessions_usage = (
            (not has_usage)
            and has_sessions
            and bool(session_columns & LEGACY_SESSION_TOKEN_COLS)
        )

        # 1. Scan `session_model_usage` (or legacy `sessions` token columns ONLY when
        # `session_model_usage` does not exist) FIRST so huge `messages` tables cannot
        # starve token/cost collection under the shared 5M VM-op budget.
        if usage_recognized:
            if not _scan_usage_source(
                conn,
                acc,
                stage,
                table="session_model_usage",
                source_cols=usage_columns,
                legacy_sessions=False,
                can_use_message_weights=can_use_message_weights,
                has_message_model_col=("model" in message_columns),
                anchor_today=anchor_today,
                anchor_now=anchor_now,
                recent_start=recent_start,
                recent_bounds_info=recent_bounds_info,
                checkpoint_store=checkpoint_store,
                store_key=store_key,
            ):
                return False
            recognized_any = True
        elif legacy_sessions_usage:
            if not _scan_usage_source(
                conn,
                acc,
                stage,
                table="sessions",
                source_cols=session_columns,
                legacy_sessions=True,
                can_use_message_weights=can_use_message_weights,
                has_message_model_col=("model" in message_columns),
                anchor_today=anchor_today,
                anchor_now=anchor_now,
                recent_start=recent_start,
                recent_bounds_info=recent_bounds_info,
            ):
                return False
            recognized_any = True

        # 2. Scan `sessions` (total sessions + newest 730 active days).
        times = [k for k in ("last_activity_at", "ended_at", "started_at") if k in session_columns]
        times_sql = ", ".join(times) if times else None

        if sessions_recognized and "sqlite_budget_exceeded" not in stage.warnings:
            started = "started_at" if "started_at" in session_columns else None
            if times_sql is None:
                stage.truncated = True
                stage.add_warning("invalid_timestamp")
            try:
                store_total_sessions = int(
                    conn.execute("SELECT COUNT(*) AS n FROM sessions").fetchone()["n"] or 0
                )
                store_session_days: set[dt.date] = set()
                store_days_capped = False
                store_invalid_ts = False
                if started is not None:
                    s_rows = conn.execute(
                        f"SELECT hu_valid_day({started}, ?) AS day,"
                        f" COUNT(*) AS n FROM sessions WHERE {started} IS NOT NULL"
                        " GROUP BY day ORDER BY day DESC LIMIT 732",
                        (anchor_now,),
                    )
                    for row in s_rows:
                        day = parse_iso_day(row["day"])
                        if day is None or not is_valid_calendar_day(day, max_valid_day):
                            # WHERE started IS NOT NULL already excluded genuine NULLs, so
                            # any NULL/invalid date conversion means invalid timestamp (R4 #5, R5 #3).
                            store_invalid_ts = True
                            continue
                        if day in store_session_days:
                            continue
                        if len(store_session_days) >= 730:
                            store_days_capped = True
                            break
                        store_session_days.add(day)
                stage.total_sessions += store_total_sessions
                stage.session_days |= store_session_days
                if store_invalid_ts:
                    stage.truncated = True
                    stage.add_warning("invalid_timestamp")
                if store_days_capped:
                    stage.truncated = True
                    stage.add_warning("session_days_capped")
                stage.has_sessions_section = True
                recognized_any = True
            except sqlite3.Error as error:
                _record_sqlite_error(stage, error, "sessions")

        # 3. Count today's active sessions and prompts across BOTH sessions metadata and in-day
        # messages (R6 #1-R14 #3, #6.14). In-window rows come from _window_rows_multi() / _window_rows();
        # sessions and prompts share one scan per table, and the all-time prompt count is free to use
        # the role index.
        budget_ok = "sqlite_budget_exceeded" not in stage.warnings
        msg_is_text = (
            budget_ok
            and messages_recognized
            and _is_text_affinity_column(conn, "messages", "timestamp")
        )
        msg_ts_index, msg_prompt_index = (
            _select_window_indexes(conn, "messages", "timestamp", include_role_composite=True)
            if budget_ok and messages_recognized and not msg_is_text
            else (None, None)
        )
        msg_text_index = (
            _select_text_index(conn, "messages", "timestamp")
            if budget_ok and messages_recognized and msg_is_text
            else None
        )

        can_session_today = budget_ok and sessions_recognized and times_sql is not None and "id" in session_columns
        can_message_today = budget_ok and messages_recognized and "session_id" in message_columns
        compressed = (
            " AND COALESCE(_compressed_summary, 0) = 0"
            if messages_recognized and "_compressed_summary" in message_columns
            else ""
        )
        prompt = f"(role = 'user'{compressed})"
        # Today's prompts counted by the shared in-window scan; None until a messages scan has run.
        store_today_prompts: int | None = None
        if can_session_today and can_message_today:
            try:
                msg_from, msg_params = _window_rows(
                    "messages", "timestamp", msg_ts_index, msg_text_index,
                    anchor_now, today_start, tomorrow_start,
                )
                sess_max_clauses = max(1, 450 - len(msg_from))
                sess_from, sess_params = _window_rows_multi(
                    conn, "sessions", times, anchor_now, today_start, tomorrow_start,
                    max_clauses=sess_max_clauses,
                )
                # UNION ALL keeps every in-window message so SUM(p) counts prompts, while
                # COUNT(DISTINCT sid) deduplicates session ids across both tables (R12 #1).
                parts = [f"SELECT CAST(id AS TEXT) AS sid, 0 AS p {clause}" for clause in sess_from]
                parts += [
                    f"SELECT CAST(session_id AS TEXT) AS sid, {prompt} AS p {clause}" for clause in msg_from
                ]
                row = conn.execute(
                    "SELECT COUNT(DISTINCT sid) AS n, COALESCE(SUM(p), 0) AS n_p"
                    " FROM (" + " UNION ALL ".join(parts) + ")",
                    sess_params + msg_params,
                ).fetchone()
                store_today_sessions = int(row["n"] or 0)
                store_today_prompts = int(row["n_p"] or 0)
                stage.today_sessions += store_today_sessions
                stage.has_today_sessions = True
                if store_today_sessions > 0:
                    stage.session_days.add(anchor_today)
            except sqlite3.Error as error:
                _record_sqlite_error(stage, error, "today sessions/messages")
        elif can_session_today:
            try:
                sess_from, sess_params = _window_rows_multi(
                    conn, "sessions", times, anchor_now, today_start, tomorrow_start,
                    max_clauses=450,
                )
                if len(sess_from) == 1:
                    sql = f"SELECT COUNT(*) AS n {sess_from[0]}"
                else:
                    sql = "SELECT COUNT(*) AS n FROM (" + " UNION ALL ".join(
                        f"SELECT 1 {clause}" for clause in sess_from
                    ) + ")"
                store_today_sessions = int(conn.execute(sql, sess_params).fetchone()["n"] or 0)
                stage.today_sessions += store_today_sessions
                stage.has_today_sessions = True
                if store_today_sessions > 0:
                    stage.session_days.add(anchor_today)
            except sqlite3.Error as error:
                _record_sqlite_error(stage, error, "today sessions")
        elif can_message_today:
            try:
                msg_from, msg_params = _window_rows(
                    "messages", "timestamp", msg_ts_index, msg_text_index,
                    anchor_now, today_start, tomorrow_start,
                )
                if len(msg_from) == 1:
                    row = conn.execute(
                        "SELECT COUNT(DISTINCT CAST(session_id AS TEXT)) AS n,"
                        f" COALESCE(SUM({prompt}), 0) AS n_p {msg_from[0]}",
                        msg_params,
                    ).fetchone()
                else:
                    row = conn.execute(
                        "SELECT COUNT(DISTINCT sid) AS n, COALESCE(SUM(p), 0) AS n_p FROM ("
                        + " UNION ALL ".join(
                            f"SELECT CAST(session_id AS TEXT) AS sid, {prompt} AS p {clause}"
                            for clause in msg_from
                        )
                        + ")",
                        msg_params,
                    ).fetchone()
                store_today_sessions = int(row["n"] or 0)
                store_today_prompts = int(row["n_p"] or 0)
                stage.today_sessions += store_today_sessions
                stage.has_today_sessions = True
                if store_today_sessions > 0:
                    stage.session_days.add(anchor_today)
            except sqlite3.Error as error:
                _record_sqlite_error(stage, error, "today messages")

        if messages_recognized and "sqlite_budget_exceeded" not in stage.warnings:
            try:
                if store_today_prompts is not None:
                    # Today's prompts came from the shared in-window scan, so the all-time count
                    # is a lone query free to use any role index (R8 #2, R12 #1).
                    store_total_prompts = int(
                        conn.execute(
                            f"SELECT COUNT(*) AS n FROM messages WHERE role = 'user'{compressed}"
                        ).fetchone()["n"]
                        or 0
                    )
                elif msg_prompt_index is not None:
                    # Messages were not scanned for today's sessions (no session_id column):
                    # leave the all-time count free to use any role index and force the verified
                    # timestamp / (role, timestamp) index for the daily prompt branches (R8 #2).
                    store_total_prompts = int(
                        conn.execute(
                            f"SELECT COUNT(*) AS n FROM messages WHERE role = 'user'{compressed}"
                        ).fetchone()["n"]
                        or 0
                    )
                    p_idx = _quote_sql_ident(msg_prompt_index)
                    sub_sql = []
                    sub_params = []
                    for cond, cparams in _window_range_branches("timestamp", anchor_now, today_start, tomorrow_start):
                        sub_sql.append(
                            f"(SELECT COUNT(*) FROM messages INDEXED BY {p_idx}"
                            f" WHERE role = 'user'{compressed} AND {cond})"
                        )
                        sub_params.extend(cparams)
                    store_today_prompts = int(
                        conn.execute("SELECT (" + " + ".join(sub_sql) + ") AS n", sub_params).fetchone()["n"] or 0
                    )
                else:
                    # Unindexed fallback: single consolidated scan for both all-time and daily
                    # prompts with the lean UDF predicate to stay within VM budget (R8 #1).
                    row_prompts = conn.execute(
                        "SELECT COUNT(*) AS total_n,"
                        " COALESCE(SUM(hu_in_window(?, ?, ?, timestamp)), 0) AS today_n"
                        f" FROM messages WHERE role = 'user'{compressed}",
                        (anchor_now, today_start, tomorrow_start),
                    ).fetchone()
                    store_total_prompts = int(row_prompts["total_n"] or 0)
                    store_today_prompts = int(row_prompts["today_n"] or 0)
                stage.total_prompts += store_total_prompts
                stage.today_prompts += store_today_prompts
                stage.has_messages_section = True
                recognized_any = True
                if store_today_prompts > 0:
                    stage.session_days.add(anchor_today)
            except sqlite3.Error as error:
                _record_sqlite_error(stage, error, "messages prompts")

        if recognized_any:
            acc.merge(stage)
            return True

        acc.truncated = acc.truncated or stage.truncated
        for code in stage.warnings:
            acc.add_warning(code)
        if not (stage.warnings & {"sqlite_budget_exceeded", "sqlite_error"}):
            acc.truncated = True
            acc.add_warning("store_unreadable")
        return False
    finally:
        try:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass


def describe_plan(acc: Accumulator) -> str:
    """Historical activity is not evidence of a current subscription."""
    return "Historical provider mix" if acc.provider_tokens else HERO_LABEL


def account_snapshots(now: float) -> list[dict[str, Any]]:
    folder = hermes_home() / "usage-export"
    return [
        r
        for p in quota_io.PROVIDERS
        if (r := quota_io.read_snapshot(folder, p, now)) is not None
    ]


def build_record(
    now: dt.datetime | None = None,
    *,
    limits_only: bool = False,
    checkpoint_db: Path | str | None = None,
) -> dict[str, Any] | None:
    run_now = (now or dt.datetime.now(dt.timezone.utc)).astimezone(dt.timezone.utc)
    run_now_epoch = run_now.timestamp()
    accounting_day = run_now.astimezone().date()

    accounts = account_snapshots(run_now_epoch)
    if limits_only:
        return {
            "schemaVersion": 1,
            "id": AGENT_ID,
            "name": AGENT_NAME,
            "updatedAt": run_now.isoformat(),
            "accountingDate": day_string(accounting_day),
            "ready": True,
            "hasLocalStats": False,
            "hasPromptStats": False,
            "tierLabel": HERO_LABEL,
            "limits": [],
            "usageStatusText": "",
            "authHelpText": "",
            "scope": "device",
            "accounts": accounts,
            "details": {
                "scope": "device",
                "coverage": "quota snapshots only",
                "dailyAttribution": "skipped (--limits-only)",
                "providerKeySpace": "canonical",
                "truncated": False,
                "saturated": False,
                "warnings": [],
                "stores": {"found": 0, "scanned": 0, "failed": 0},
                "totals": {},
                "tasks": {},
                "providers": {},
            },
        }

    acc = Accumulator()
    stores = store_paths(acc)
    if not stores and not accounts and not acc.truncated:
        return None

    found = len(stores)
    scanned = 0
    failed = 0
    checkpoint_store: CheckpointStore | None = (
        CheckpointStore.open(checkpoint_db)
        if (checkpoint_db is not None and stores)
        else None
    )
    try:
        for path in stores:
            try:
                conn = connect(path)
            except (sqlite3.Error, OSError, ValueError) as error:
                failed += 1
                acc.truncated = True
                acc.add_warning("store_unreadable")
                print(f"hermes-usage: cannot read {path}: {error}", file=sys.stderr)
                continue
            try:
                if scan_store(
                    conn,
                    acc,
                    today=accounting_day,
                    now_epoch=run_now_epoch,
                    checkpoint_store=checkpoint_store,
                    store_key=str(path),
                ):
                    scanned += 1
                else:
                    failed += 1
                    acc.truncated = True
            except sqlite3.Error as error:
                failed += 1
                _record_sqlite_error(acc, error, f"skipping {path}")
            except (OSError, ValueError) as error:
                failed += 1
                acc.truncated = True
                acc.add_warning("store_unreadable")
                print(f"hermes-usage: skipping {path}: {error}", file=sys.stderr)
            finally:
                conn.close()
    finally:
        if checkpoint_store is not None:
            checkpoint_store.close()

    days = recent_dates(WEEK_DAYS, today=accounting_day)
    recent: list[dict[str, Any]] = []
    if acc.has_observed_tokens or acc.days_with_missing_tokens:
        for day_str in days:
            day_obj = dt.date.fromisoformat(day_str)
            has_obs = day_obj in acc.days_with_observed_tokens
            has_miss = day_obj in acc.days_with_missing_tokens
            if has_miss and not has_obs:
                # Cost-only day: tokens unavailable, never fabricated as zero (R3 #3).
                recent.append({"date": day_str, "messageCount": None})
            elif has_obs:
                # Complete day: nearest rounding; partial day: conservative floor
                # so lower-bound formatting ("≥") never overstates observed share (R4 #3).
                if has_miss:
                    raw_day = acc.tokens_by_day_floor.get(day_obj, 0) // SHARE_SCALE
                else:
                    raw_day = round_scaled_tokens(acc.tokens_by_day.get(day_obj, 0))
                bounded_day = bound_aggregate(raw_day, acc)
                day_entry: dict[str, Any] = {"date": day_str, "messageCount": bounded_day}
                if has_miss and bounded_day is not None:
                    day_entry["partial"] = True
                recent.append(day_entry)
            elif acc.has_observed_tokens:
                recent.append({"date": day_str, "messageCount": 0})
            else:
                recent.append({"date": day_str, "messageCount": None})

    # Exact union of session_days and observed active_intervals (excludes span-smeared idle days).
    all_intervals: list[tuple[dt.date, dt.date]] = list(acc.active_intervals)
    for d in acc.session_days:
        all_intervals.append((d, d))
    merged_intervals = merge_date_intervals(all_intervals)
    active_days_total = sum(end.toordinal() - start.toordinal() + 1 for start, end in merged_intervals)
    active_dates_tail = tail_dates_from_intervals(merged_intervals, MAX_ACTIVE_DATES)

    today_obs = accounting_day in acc.days_with_observed_tokens
    today_miss = accounting_day in acc.days_with_missing_tokens
    today_unavailable = today_miss and not today_obs
    today_total_bounded: int | None = None
    today_models_bounded: dict[str, int] | None = None
    today_tokens_partial = False
    if acc.has_observed_tokens and not today_unavailable:
        if today_miss:
            # Conservative downward floor for partial today total (R4 #3).
            today_total_raw = acc.today_total_tokens_floor_scaled // SHARE_SCALE
            today_shares_source = acc.today_tokens_by_model_floor
        else:
            today_total_raw = round_scaled_tokens(acc.today_total_tokens_scaled)
            today_shares_source = acc.today_tokens_by_model
        today_total_bounded = bound_aggregate(today_total_raw, acc)
        if today_total_bounded is not None:
            today_tokens_partial = today_miss
            # Deterministic top-N ranking before overflow folding (R4 #2).
            folded_today_shares = fold_scaled_today_models(
                today_shares_source, cap=MAX_MODELS, acc=acc
            )
            allocated_today_models = allocate_integer_breakdown(
                folded_today_shares, today_total_bounded
            )
            today_models_bounded = {}
            for model_name, model_count in allocated_today_models.items():
                bounded = bound_aggregate(model_count, acc)
                if bounded is not None:
                    today_models_bounded[model_name] = bounded

    folded_models, folded_model_missing = fold_model_buckets(
        acc.tokens_by_model, acc.model_missing_components, cap=MAX_MODELS, acc=acc
    )
    model_usage_bounded: dict[str, dict[str, Any]] = {}
    for model_name, bucket in folded_models.items():
        entry: dict[str, Any] = {k: bound_aggregate(v, acc) for k, v in bucket.items()}
        missing_keys = folded_model_missing.get(model_name, set())
        partial_keys = sorted(k for k in missing_keys if entry.get(k) is not None)
        if partial_keys:
            entry["partialComponents"] = partial_keys
            if any(k in CORE_TOKEN_KEYS for k in partial_keys):
                acc.truncated = True
        model_usage_bounded[model_name] = entry

    (
        folded_p_tokens,
        folded_p_has,
        folded_p_missing,
        folded_p_sub,
        folded_p_details,
    ) = fold_provider_buckets(acc, cap=MAX_MODELS)
    folded_tasks = fold_task_buckets(acc.task_details, cap=MAX_TASKS, acc=acc)

    details_totals = finalize_detail_bucket(acc.details, acc) if acc.has_usage_section else {}
    details_tasks = {k: finalize_detail_bucket(v, acc) for k, v in folded_tasks.items()}
    details_providers = {k: finalize_detail_bucket(v, acc) for k, v in folded_p_details.items()}

    provider_usage: dict[str, dict[str, Any]] = {}
    for provider, tokens in sorted(
        folded_p_tokens.items(), key=lambda item: (-item[1], item[0])
    ):
        p_tokens = bound_aggregate(tokens, acc) if provider in folded_p_has else None
        p_sub = (
            bound_aggregate(folded_p_sub.get(provider, 0), acc)
            if provider in folded_p_has
            else None
        )
        p_detail = details_providers.get(provider, {})
        raw_est = p_detail.get("estimatedUsd")
        raw_act = p_detail.get("actualUsd")
        p_entry: dict[str, Any] = {
            "tokens": p_tokens,
            "subscriptionTokens": p_sub,
            "estimatedCostUsd": round(raw_est, 6) if raw_est is not None else None,
            "actualCostUsd": round(raw_act, 6) if raw_act is not None else None,
        }
        if p_tokens is not None and provider in folded_p_missing:
            p_entry["tokensPartial"] = True
        provider_usage[provider] = p_entry

    if acc.checkpoint_multiday_used > 0:
        daily_attribution = (
            "local_delta_checkpoints"
            if acc.checkpoint_multiday_fallback == 0
            else "local_delta_checkpoints_with_fallback"
        )
    else:
        daily_attribution = "estimated from assistant-message activity or row times"

    record: dict[str, Any] = {
        "schemaVersion": 1,
        "id": AGENT_ID,
        "name": AGENT_NAME,
        "updatedAt": run_now.isoformat(),
        "accountingDate": day_string(accounting_day),
        "ready": True,
        "hasLocalStats": scanned > 0,
        "hasPromptStats": scanned > 0 and acc.has_messages_section,
        "tierLabel": describe_plan(acc),
        "limits": [],
        "usageStatusText": "",
        "authHelpText": "",
        "scope": "device",
        "accounts": accounts,
        "details": {
            "scope": "device",
            "coverage": "bounded local history",
            "dailyAttribution": daily_attribution,
            "providerKeySpace": "canonical",
            "truncated": acc.truncated,
            "saturated": acc.saturated,
            "warnings": [],
            "stores": {"found": found, "scanned": scanned, "failed": failed},
            "totals": details_totals,
            "tasks": details_tasks,
            "providers": details_providers,
        },
    }

    if scanned > 0:
        if acc.has_messages_section:
            record["todayPrompts"] = bound_aggregate(acc.today_prompts, acc)
            record["totalPrompts"] = bound_aggregate(acc.total_prompts, acc)
        if acc.has_sessions_section:
            record["totalSessions"] = bound_aggregate(acc.total_sessions, acc)
        if acc.has_today_sessions:
            record["todaySessions"] = bound_aggregate(acc.today_sessions, acc)
        if acc.has_usage_section:
            if acc.has_observed_tokens and not today_unavailable:
                record["todayTotalTokens"] = today_total_bounded
                if today_tokens_partial:
                    record["todayTokensPartial"] = True
                if today_models_bounded is not None:
                    record["todayTokensByModel"] = today_models_bounded
            if recent:
                record["recentDays"] = recent
            record["modelUsage"] = model_usage_bounded
            record["providerUsage"] = provider_usage
        record["activeDays"] = bound_aggregate(active_days_total, acc)
        record["activeDates"] = active_dates_tail
    else:
        record["details"]["totals"] = {}
        record["details"]["tasks"] = {}
        record["details"]["providers"] = {}

    # Sync flags and warnings after all bound_aggregate() calls so late saturation is never dropped.
    record["details"]["truncated"] = acc.truncated
    record["details"]["saturated"] = acc.saturated
    record["details"]["warnings"] = sorted(acc.warnings)[:MAX_WARNINGS]

    return record


def _model_bucket_sort_key(item: tuple[str, dict[str, Any]]) -> tuple[int, int, str]:
    name, bucket = item
    primary = sum(
        v
        for k in TOKEN_COMPONENT_KEYS
        if isinstance((v := bucket.get(k)), int) and not isinstance(v, bool)
    )
    reasoning = bucket.get("reasoningTokens")
    r_val = reasoning if isinstance(reasoning, int) and not isinstance(reasoning, bool) else 0
    return (-primary, -r_val, name)


def _add_record_warning(record: dict[str, Any], code: str) -> None:
    details = record.get("details")
    if not isinstance(details, dict):
        return
    details["truncated"] = True
    existing = details.get("warnings")
    warnings = set(existing) if isinstance(existing, list) else set()
    if len(warnings) < MAX_WARNINGS or code in warnings:
        warnings.add(code)
    details["warnings"] = sorted(warnings)[:MAX_WARNINGS]


def _fold_model_usage(
    models: dict[str, dict[str, Any]],
    max_entries: int = 32,
    record: dict[str, Any] | None = None,
) -> dict[str, dict[str, Any]]:
    """Keep top models and fold overflow into 'other' while preserving exact token
    component sums and partialComponents metadata."""
    if len(models) <= max_entries:
        return dict(models)
    non_other = [
        (k, v)
        for k, v in sorted(models.items(), key=_model_bucket_sort_key)
        if k != "other"
    ]
    keep_limit = max(0, max_entries - 1)
    kept = non_other[:keep_limit]
    overflow = non_other[keep_limit:]

    merged = empty_bucket()
    missing: set[str] = set()
    sources = ([models["other"]] if "other" in models and isinstance(models["other"], dict) else []) + [
        b for _, b in overflow if isinstance(b, dict)
    ]
    has_reasoning_field = any("reasoningTokens" in b for b in sources)
    fold_keys = MODEL_BUCKET_KEYS if has_reasoning_field else TOKEN_COMPONENT_KEYS
    saturated_keys: set[str] = set()
    for b in sources:
        b_partial = set(b.get("partialComponents") or ())
        for k in fold_keys:
            if k in saturated_keys:
                continue
            val = b.get(k)
            if isinstance(val, int) and not isinstance(val, bool) and val >= 0:
                new_val = (merged[k] or 0) + val
                if new_val > MAX_AGGREGATE_VALUE:
                    merged[k] = None
                    saturated_keys.add(k)
                else:
                    merged[k] = new_val
                if k in b_partial:
                    missing.add(k)
            else:
                missing.add(k)

    other_entry: dict[str, Any] = {k: merged[k] for k in fold_keys}
    partial_keys = sorted(k for k in missing if other_entry.get(k) is not None)
    if partial_keys:
        other_entry["partialComponents"] = partial_keys

    if saturated_keys and record is not None and isinstance(record.get("details"), dict):
        record["details"]["saturated"] = True
        _add_record_warning(record, "counter_saturated")

    folded = dict(kept)
    folded["other"] = other_entry
    return folded


def _fold_today_models(tbm: dict[str, int], max_entries: int = 32) -> dict[str, int]:
    """Keep top models and fold omitted shares into 'other' so the sum always reconciles."""
    if len(tbm) <= max_entries:
        return tbm
    non_other = [
        (k, v)
        for k, v in sorted(tbm.items(), key=lambda item: (-item[1], item[0]))
        if k != "other"
    ]
    keep_limit = max(0, max_entries - 1)
    kept = non_other[:keep_limit]
    overflow = tbm.get("other", 0) + sum(v for _, v in non_other[keep_limit:])
    folded = dict(kept)
    folded["other"] = overflow
    return folded


def serialize_record(record: dict[str, Any]) -> str:
    """Serialize under MAX_RECORD_BYTES, degrading gracefully without breaking
    modelUsage/todayTokensByModel reconciliation or hiding truncation (R2 #6)."""
    payload = json.dumps(record, separators=(",", ":"), allow_nan=False) + "\n"
    if len(payload.encode("utf-8")) <= MAX_RECORD_BYTES:
        return payload

    out = dict(record)
    if isinstance(out.get("details"), dict):
        details_copy = dict(out["details"])
        if isinstance(details_copy.get("warnings"), list):
            details_copy["warnings"] = list(details_copy["warnings"])
        out["details"] = details_copy

    _add_record_warning(out, "payload_truncated")

    models = out.get("modelUsage")
    if isinstance(models, dict) and len(models) > 32:
        out["modelUsage"] = _fold_model_usage(models, max_entries=32, record=out)
        _add_record_warning(out, "model_buckets_folded")
    if "activeDates" in out and isinstance(out["activeDates"], list):
        out["activeDates"] = out["activeDates"][-90:]
    tbm = out.get("todayTokensByModel")
    if isinstance(tbm, dict) and len(tbm) > 32:
        out["todayTokensByModel"] = _fold_today_models(tbm, max_entries=32)
        _add_record_warning(out, "model_buckets_folded")

    payload = json.dumps(out, separators=(",", ":"), allow_nan=False) + "\n"
    if len(payload.encode("utf-8")) <= MAX_RECORD_BYTES:
        return payload

    out.pop("modelUsage", None)
    out.pop("todayTokensByModel", None)
    if "activeDates" in out:
        out["activeDates"] = []
    _add_record_warning(out, "payload_truncated")
    payload = json.dumps(out, separators=(",", ":"), allow_nan=False) + "\n"
    if len(payload.encode("utf-8")) > MAX_RECORD_BYTES:
        raise ValueError("record exceeds payload ceiling")
    return payload


def write_record(record: dict[str, Any], target_dir: Path | None = None) -> Path:
    """Atomically publish under retained, validated nofollow directory handles."""
    target = target_dir if target_dir is not None else usage_dir()
    try:
        payload = serialize_record(record).encode("utf-8")
    except ValueError as error:
        raise OSError("record exceeds payload ceiling") from error
    quota_io.atomic_write(target, AGENT_ID + ".json", payload)
    return target / (AGENT_ID + ".json")


def main(argv: list[str] | None = None) -> int:
    sys.stderr = CappedStderr(sys.stderr, MAX_STDERR_BYTES)
    parser = argparse.ArgumentParser(
        description="Print or write the Hermes Agent usage record as JSON."
    )
    parser.add_argument("--write", action="store_true", help="Write the record into the agents usage directory")
    parser.add_argument("--force", action="store_true", help="Accepted for omarchy-agent-usage-* compatibility")
    parser.add_argument("--limits-only", action="store_true", help="Skip SQLite store scanning and emit fresh account quota snapshots only")
    parser.add_argument(
        "--checkpoint-db",
        default=None,
        help="Optional private SQLite path for local multi-day delta checkpointing (skipped with --limits-only)",
    )
    args = parser.parse_args(argv)

    # Cross-instance lifecycle lock is owned by the supervisor, not this worker.
    record = build_record(
        limits_only=args.limits_only,
        checkpoint_db=None if args.limits_only else args.checkpoint_db,
    )
    if record is None:
        print(
            "hermes-usage: no Hermes Agent session store found "
            f"(looked in {hermes_home()})",
            file=sys.stderr,
        )
        return 1

    if args.write:
        try:
            path = write_record(record)
        except OSError as error:
            print(f"hermes-usage: {error}", file=sys.stderr)
            return 1
        print(f"hermes-usage: wrote {path}", file=sys.stderr)
        return 0

    try:
        sys.stdout.write(serialize_record(record))
    except ValueError as error:
        print(f"hermes-usage: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
