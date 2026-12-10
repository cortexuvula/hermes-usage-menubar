#!/usr/bin/python3
# omarchy:summary=Print the Hermes Agent usage record as JSON
# omarchy:args=[--force] [--limits-only] [--write]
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

    hermes-usage.py                # print the record on stdout
    hermes-usage.py --write        # write it into the agents usage directory
    hermes-usage.py --limits-only  # skip SQLite scanning; emit quota snapshots only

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
from typing import Any, Iterable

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
    if profiles.is_dir():
        try:
            inspected: list[tuple[str, str]] = []
            with os.scandir(profiles) as entries:
                for i, entry in enumerate(entries):
                    if i >= MAX_PROFILE_ENTRIES:
                        if acc is not None:
                            acc.truncated = True
                            acc.add_warning("store_unreadable")
                        break
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            inspected.append((entry.name, entry.path))
                    except OSError:
                        if acc is not None:
                            acc.truncated = True
                            acc.add_warning("store_unreadable")
            for _, entry_path in sorted(inspected, key=lambda item: item[0]):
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
        except OSError:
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
    return dict(
        rows=0,
        calls=None,
        unknownCallRows=0,
        tokens=None,
        partialTokens=False,
        reasoning=None,
        cacheRead=None,
        cacheWrite=None,
        estimatedUsd=None,
        actualUsd=None,
        latestStatusRows={k: 0 for k in ("estimated", "actual", "included", "unknown")},
    )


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
    if (
        src["partialTokens"]
        or (dst_had_missing_only and src["tokens"] is not None and src["rows"] > 0)
        or (src_had_missing_only and dst["tokens"] is not None)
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
    add_detail(
        groups.setdefault(key, new_detail_bucket()),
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

    def add_warning(self, code: str) -> None:
        if len(self.warnings) < MAX_WARNINGS or code in self.warnings:
            self.warnings.add(code)

    def add_tokens(self, model: str, bucket: dict[str, int | None]) -> None:
        if model not in self.tokens_by_model and len(self.tokens_by_model) >= MAX_TRACKED_BUCKETS:
            model = "other"
            self.truncated = True
            self.add_warning("model_buckets_folded")
        target = self.tokens_by_model.setdefault(model, empty_bucket())
        missing = self.model_missing_components.setdefault(model, set())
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
        # Accumulate all models without first-come capping; deterministic
        # top-N ranking + 'other' overflow folding happens in build_record() (R4 #2).
        if scaled_tokens > 0:
            self.today_tokens_by_model[model] = self.today_tokens_by_model.get(model, 0) + scaled_tokens
            self.today_total_tokens_scaled += scaled_tokens
        fl = scaled_tokens if floor_scaled_tokens is None else floor_scaled_tokens
        if fl > 0:
            self.today_tokens_by_model_floor[model] = self.today_tokens_by_model_floor.get(model, 0) + fl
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

        for model, bucket in other.tokens_by_model.items():
            target_model = model
            if target_model not in self.tokens_by_model and len(self.tokens_by_model) >= MAX_TRACKED_BUCKETS:
                target_model = "other"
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
            self.today_tokens_by_model[model] = self.today_tokens_by_model.get(model, 0) + val
        for model, val in other.today_tokens_by_model_floor.items():
            self.today_tokens_by_model_floor[model] = self.today_tokens_by_model_floor.get(model, 0) + val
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
    col: str, today_start: float, tomorrow_start: float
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
    lo, hi = str(max(0, int(today_start) - 1)), str(int(tomorrow_start))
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
        for cond, cparams in _text_window_branches(col, today_start, tomorrow_start):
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
                for cond, cparams in _text_window_branches(col, today_start, tomorrow_start):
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
    sec_lo = max(0.0, today_start)
    ms_lo = max(4102444800.0, today_start * 1000.0 - 1.0)
    ms_hi = min(4102444800000.0, tomorrow_start * 1000.0 + 1.0)
    win = (anchor_now, today_start, tomorrow_start)
    c_bin = f"{col} COLLATE BINARY"
    return [
        (
            f"{c_bin} >= ? AND {c_bin} < ? AND {c_bin} <= 4102444800"
            f" AND typeof({col}) IN ('integer', 'real')"
            f" AND hu_in_window(?, ?, ?, {col}) = 1",
            (sec_lo, tomorrow_start, *win),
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
) -> dict[str, dict[dt.date, int]]:
    """Assistant messages per session per local day — the activity shape used
    to place a session's token counters on the calendar.

    Validates source timestamps (integer, real, or numeric text) via
    hu_valid_day/clean_epoch against [0, now_epoch + FUTURE_SKEW_TOLERANCE_SECONDS]
    BEFORE counting weights (R4 #4, R5 #3), excludes _compressed_summary rows when
    present, and charges excluded groups to MAX_DAY_GROUPS (R2 #7).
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

    _register_sql_helpers(conn)
    reference_now = now_epoch if now_epoch is not None else dt.datetime.now().timestamp()
    max_valid_day = dt.date.fromtimestamp(reference_now)

    weights: dict[str, dict[dt.date, int]] = {}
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
                    return weights
                groups += 1
                day = parse_iso_day(row["day"])
                if day is None or not is_valid_calendar_day(day, max_valid_day):
                    if acc is not None:
                        acc.truncated = True
                        acc.add_warning("invalid_timestamp")
                    continue
                bucket = weights.setdefault(session, {})
                bucket[day] = bucket.get(day, 0) + int(row["messages"] or 0)
        except sqlite3.Error as error:
            if last_session is not None:
                weights.pop(last_session, None)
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
    anchor_today: dt.date,
    anchor_now: float,
    recent_start: dt.date,
    recent_bounds_info: tuple[
        tuple[tuple[dt.date, float, float, int, int, int, int], ...], int
    ],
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

    def _need_session_weights(sid: str) -> None:
        nonlocal sessions_capped
        if not sid or sid in sessions_needing_weights:
            return
        if len(sessions_needing_weights) < MAX_SESSION_IDS:
            sessions_needing_weights[sid] = None
        else:
            sessions_capped = True

    # Lightweight buffer ONLY for multi-day token rows overlapping [recent_start, anchor_today]
    # when `messages` is available to supply message_day_weights().
    buffered_multiday: list[
        tuple[str, str, int, bool, float, float, dt.date, dt.date]
    ] = []
    # Compact in-flight aggregation for undated rows (O(sessions * models), never buffers raw rows).
    pending_undated_tokens: dict[str, dict[str, int]] = {}
    pending_undated_observed_sessions: set[str] = set()
    pending_undated_missing_sessions: set[str] = set()

    seen = 0
    usage_capped = False
    error_context = "sessions legacy usage" if legacy_sessions else "session_model_usage"
    try:
        cursor = conn.execute(
            f"SELECT {selection} FROM {table} LIMIT {MAX_USAGE_ROWS + 1}"
        )
        for row in cursor:
            seen += 1
            if seen > MAX_USAGE_ROWS:
                usage_capped = True
                seen = MAX_USAGE_ROWS
                break

            model = clean_model_name(row["model"])
            input_tokens = optional_token(row, "input_tokens", source_cols, stage)
            output_tokens = optional_token(row, "output_tokens", source_cols, stage)
            cache_read = optional_token(row, "cache_read_tokens", source_cols, stage)
            cache_write = optional_token(row, "cache_write_tokens", source_cols, stage)
            reasoning_tokens = (
                optional_token(row, "reasoning_tokens", source_cols, stage)
                if has_reasoning_col
                else None
            )
            raw_calls = row["api_call_count"]
            parsed_calls = None if raw_calls is None else clamp_token(raw_calls, stage)
            parsed_est_cost = finite_cost(row["estimated_cost_usd"], stage)
            parsed_act_cost = finite_cost(row["actual_cost_usd"], stage)

            core_cache = (input_tokens, output_tokens, cache_read, cache_write)
            bucket: dict[str, int | None] = {
                "inputTokens": input_tokens,
                "outputTokens": output_tokens,
                "cacheReadInputTokens": cache_read,
                "cacheCreationInputTokens": cache_write,
                "reasoningTokens": reasoning_tokens,
            }
            row_has_tokens = any(v is not None for v in core_cache)
            row_has_missing_component = any(v is None for v in core_cache)
            total_int = sum(v for v in core_cache if v is not None)
            if row_has_tokens:
                stage.has_observed_tokens = True

            raw_in_missing = ("input_tokens" not in source_cols) or (row["input_tokens"] is None)
            raw_out_missing = ("output_tokens" not in source_cols) or (row["output_tokens"] is None)
            raw_cr_missing = ("cache_read_tokens" not in source_cols) or (row["cache_read_tokens"] is None)
            raw_cw_missing = ("cache_write_tokens" not in source_cols) or (row["cache_write_tokens"] is None)
            raw_reas_missing = (not has_reasoning_col) or (row["reasoning_tokens"] is None)
            if raw_in_missing or raw_out_missing:
                stage.truncated = True
                stage.add_warning("missing_core_tokens")
            if raw_cr_missing or raw_cw_missing or raw_reas_missing:
                stage.add_warning("missing_optional_tokens")

            stage.add_tokens(model, bucket)
            detail_kwargs = dict(
                row_has_tokens=row_has_tokens,
                row_has_missing_component=row_has_missing_component,
                has_reasoning_col=has_reasoning_col,
                has_cache_read_col=has_cache_read_col,
                has_cache_write_col=has_cache_write_col,
                acc=stage,
                parsed_calls=parsed_calls,
                calls_parsed=True,
                parsed_reasoning=reasoning_tokens,
                reasoning_parsed=True,
                parsed_cache_read=cache_read,
                cache_read_parsed=True,
                parsed_cache_write=cache_write,
                cache_write_parsed=True,
                parsed_est_cost=parsed_est_cost,
                parsed_act_cost=parsed_act_cost,
                costs_parsed=True,
            )
            add_detail(stage.details, row, total_int, **detail_kwargs)
            add_task_group(
                stage.task_details,
                "unknown" if row["task"] is None else (row["task"] or "ordinary"),
                row,
                total_int,
                **detail_kwargs,
            )

            # Unified canonical provider key for BOTH providerUsage and details.providers.
            provider = stage.resolve_provider_key(row["billing_provider"])
            add_detail(
                stage.provider_details.setdefault(provider, new_detail_bucket()),
                row,
                total_int,
                **detail_kwargs,
            )
            if row_has_tokens:
                stage.provider_has_tokens.add(provider)
                stage.provider_tokens[provider] = stage.provider_tokens.get(provider, 0) + total_int
            else:
                stage.provider_tokens.setdefault(provider, 0)
            if row_has_missing_component:
                stage.provider_missing_tokens.add(provider)
            mode = str(row["billing_mode"] or "")
            if mode == "subscription_included" and row_has_tokens:
                stage.provider_sub_tokens[provider] = stage.provider_sub_tokens.get(provider, 0) + total_int

            # Resolve row timestamps.
            if legacy_sessions:
                raw_first = row["first_seen"]
                first_seen = clean_epoch(raw_first, anchor_now)
                if raw_first is not None and first_seen is None:
                    stage.truncated = True
                    stage.add_warning("invalid_timestamp")
                last_seen = None
                for raw_ts in (row["_last_act"], row["_ended_at"]):
                    if raw_ts is None:
                        continue
                    parsed_ts = clean_epoch(raw_ts, anchor_now)
                    if parsed_ts is None:
                        stage.truncated = True
                        stage.add_warning("invalid_timestamp")
                    elif last_seen is None:
                        last_seen = parsed_ts
                if last_seen is None:
                    last_seen = first_seen
            else:
                raw_first = row["first_seen"]
                raw_last = row["last_seen"]
                first_seen = clean_epoch(raw_first, anchor_now)
                last_seen = clean_epoch(raw_last, anchor_now)
                if (raw_first is not None and first_seen is None) or (
                    raw_last is not None and last_seen is None
                ):
                    stage.truncated = True
                    stage.add_warning("invalid_timestamp")

            span_start: float | None = None
            span_end: float | None = None
            row_first_day: dt.date | None = None
            row_last_day: dt.date | None = None
            if first_seen is not None and last_seen is not None:
                span_start = first_seen
                span_end = last_seen if last_seen >= first_seen else first_seen
                row_first_day = dt.date.fromtimestamp(span_start)
                row_last_day = dt.date.fromtimestamp(span_end)
            elif first_seen is not None:
                span_start = span_end = first_seen
                row_first_day = row_last_day = dt.date.fromtimestamp(first_seen)
            elif last_seen is not None:
                span_start = span_end = last_seen
                row_first_day = row_last_day = dt.date.fromtimestamp(last_seen)

            session = str(row["session_id"] or "")

            if not row_has_tokens:
                # Cost-only / missing-token row (including reasoning-only with NULL core/cache):
                # track per-day missing token coverage without fabricating zero tokens or
                # inflating activeDays (#6.11, R3 #3).
                if row_first_day is not None and row_last_day is not None:
                    for d in _recent_days_in_span(row_first_day, row_last_day, recent_start, anchor_today):
                        stage.days_with_missing_tokens.add(d)
                elif can_use_message_weights and session:
                    _need_session_weights(session)
                    pending_undated_missing_sessions.add(session)
                continue

            if row_first_day is not None and row_last_day is not None:
                if row_first_day == row_last_day:
                    # Single-day row: 100% on that day — skip message_day_weights() (#6.14).
                    if total_int > 0:
                        stage.add_active_interval(row_first_day, row_first_day)
                    if recent_start <= row_first_day <= anchor_today:
                        stage.days_with_observed_tokens.add(row_first_day)
                        if row_has_missing_component:
                            stage.days_with_missing_tokens.add(row_first_day)
                        if total_int > 0:
                            exact = total_int * SHARE_SCALE
                            stage.add_day(row_first_day, exact, floor_scaled_tokens=exact)
                            if row_first_day == anchor_today:
                                stage.add_today_model(model, exact, floor_scaled_tokens=exact)
                elif row_last_day < recent_start or row_first_day > anchor_today:
                    # Multi-day row completely outside recent 7-day window: cannot affect
                    # today or recentDays; record only observed boundary days when total > 0 (#6.11, #6.14).
                    if total_int > 0:
                        stage.add_active_interval(row_first_day, row_first_day)
                        stage.add_active_interval(row_last_day, row_last_day)
                elif can_use_message_weights and session:
                    # Multi-day row overlapping [recent_start, anchor_today]: defer to message_day_weights().
                    assert span_start is not None and span_end is not None
                    _need_session_weights(session)
                    buffered_multiday.append(
                        (
                            session,
                            model,
                            total_int,
                            row_has_missing_component,
                            span_start,
                            span_end,
                            row_first_day,
                            row_last_day,
                        )
                    )
                else:
                    assert span_start is not None and span_end is not None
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
            elif can_use_message_weights and session:
                # Undated row: aggregate in-flight by (session, model) and resolve after message_day_weights().
                _need_session_weights(session)
                pending_undated_observed_sessions.add(session)
                if row_has_missing_component:
                    pending_undated_missing_sessions.add(session)
                if total_int > 0:
                    model_map = pending_undated_tokens.setdefault(session, {})
                    model_map[model] = model_map.get(model, 0) + total_int
            else:
                # Undated usage row with no message-day evidence: retain in
                # historical totals only and mark daily coverage incomplete.
                stage.truncated = True
                stage.add_warning("invalid_timestamp")
    except sqlite3.Error as error:
        _record_sqlite_error(acc, error, error_context)
        return False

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
    weights_by_session = (
        message_day_weights(conn, list(sessions_needing_weights), stage, now_epoch=anchor_now)
        if (can_use_message_weights and sessions_needing_weights)
        else {}
    )

    session_weight_index: dict[
        str, tuple[list[dt.date], list[int], list[tuple[dt.date, int]]]
    ] = {}
    for sid, day_map in weights_by_session.items():
        items = sorted((d, c) for d, c in day_map.items() if c > 0)
        if not items:
            continue
        s_days = [d for d, _ in items]
        prefix = [0]
        for _, c in items:
            prefix.append(prefix[-1] + c)
        recent_items = [(d, c) for d, c in items if recent_start <= d <= anchor_today]
        session_weight_index[sid] = (s_days, prefix, recent_items)

    session_active_spans: dict[str, list[tuple[int, int]]] = {}

    for (
        session,
        model,
        total_int,
        row_has_missing_component,
        span_start,
        span_end,
        row_first_day,
        row_last_day,
    ) in buffered_multiday:
        idx = session_weight_index.get(session)
        if idx is not None:
            s_days, prefix, recent_items = idx
            lo = bisect.bisect_left(s_days, row_first_day)
            hi = bisect.bisect_right(s_days, row_last_day)
            weight_total = prefix[hi] - prefix[lo]
            # For multi-day rows (row_first_day < row_last_day), require
            # assistant-message evidence on BOTH boundary days; otherwise
            # fall back to span attribution so Day 2 (last_seen) is never
            # zeroed out when messages only exist on Day 1.
            boundary_covered = (
                lo < hi
                and s_days[lo] == row_first_day
                and s_days[hi - 1] == row_last_day
            )
            if weight_total > 0 and boundary_covered:
                if total_int > 0:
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
        weight_total = prefix[-1]
        single_day = (len(s_days) == 1)
        for d, _ in recent_items:
            stage.days_with_observed_tokens.add(d)
        model_totals = pending_undated_tokens.get(session)
        if model_totals:
            session_active_spans.setdefault(session, []).append((0, len(s_days)))
            for model_name, summed_total in sorted(model_totals.items()):
                if summed_total <= 0:
                    continue
                for d, count in recent_items:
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
            continue
        _, _, recent_items = idx
        for d, _ in recent_items:
            stage.days_with_missing_tokens.add(d)

    # Emit deduplicated active dates per session in O(G) total time via batched compaction (R7 #1).
    for session, spans in session_active_spans.items():
        s_days = session_weight_index[session][0]
        for lo, hi in _merge_index_ranges(spans):
            for i in range(lo, hi):
                stage.add_active_interval(s_days[i], s_days[i])

    return True


def scan_store(
    conn: sqlite3.Connection,
    acc: Accumulator,
    today: dt.date | None = None,
    now_epoch: float | None = None,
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
                anchor_today=anchor_today,
                anchor_now=anchor_now,
                recent_start=recent_start,
                recent_bounds_info=recent_bounds_info,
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

        if sessions_recognized:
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
        msg_is_text = messages_recognized and _is_text_affinity_column(conn, "messages", "timestamp")
        msg_ts_index, msg_prompt_index = (
            _select_window_indexes(conn, "messages", "timestamp", include_role_composite=True)
            if messages_recognized and not msg_is_text
            else (None, None)
        )
        msg_text_index = (
            _select_text_index(conn, "messages", "timestamp")
            if messages_recognized and msg_is_text
            else None
        )

        can_session_today = sessions_recognized and times_sql is not None and "id" in session_columns
        can_message_today = messages_recognized and "session_id" in message_columns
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

        if messages_recognized:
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
            if scan_store(conn, acc, today=accounting_day, now_epoch=run_now_epoch):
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

    # Exact union of session_days, tokens_by_day, and active_intervals.
    all_intervals: list[tuple[dt.date, dt.date]] = list(acc.active_intervals)
    for d in acc.session_days:
        all_intervals.append((d, d))
    for d in acc.tokens_by_day:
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
            "dailyAttribution": "estimated from assistant-message activity or row times",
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

    _add_record_warning(record, "payload_truncated")

    models = record.get("modelUsage")
    if isinstance(models, dict) and len(models) > 32:
        record["modelUsage"] = _fold_model_usage(models, max_entries=32, record=record)
        _add_record_warning(record, "model_buckets_folded")
    record["activeDates"] = (record.get("activeDates") or [])[-90:]
    tbm = record.get("todayTokensByModel")
    if isinstance(tbm, dict) and len(tbm) > 32:
        record["todayTokensByModel"] = _fold_today_models(tbm, max_entries=32)
        _add_record_warning(record, "model_buckets_folded")

    payload = json.dumps(record, separators=(",", ":"), allow_nan=False) + "\n"
    if len(payload.encode("utf-8")) <= MAX_RECORD_BYTES:
        return payload

    record.pop("modelUsage", None)
    record.pop("todayTokensByModel", None)
    record["activeDates"] = []
    _add_record_warning(record, "payload_truncated")
    payload = json.dumps(record, separators=(",", ":"), allow_nan=False) + "\n"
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
    args = parser.parse_args(argv)

    # Cross-instance lifecycle lock is owned by the supervisor, not this worker.
    record = build_record(limits_only=args.limits_only)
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
    except ValueError:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
