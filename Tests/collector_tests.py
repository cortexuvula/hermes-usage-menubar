#!/usr/bin/python3
"""Regression test suite for collector/hermes-usage.py."""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import os
import random
import re
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
COLLECTOR_PATH = REPO_ROOT / "collector" / "hermes-usage.py"

spec = importlib.util.spec_from_file_location("hermes_usage_mod", COLLECTOR_PATH)
hu = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hu)

passes = 0
failures = 0


def expect(cond: bool, label: str) -> None:
    global passes, failures
    if cond:
        passes += 1
        print(f"  ✓ {label}")
    else:
        failures += 1
        print(f"  ✗ FAIL: {label}")


def make_memory_conn() -> sqlite3.Connection:
    conn = sqlite3.connect(":memory:", isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("CREATE TABLE sessions (id TEXT, started_at REAL, ended_at REAL, last_activity_at REAL)")
    conn.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
    conn.execute(
        "CREATE TABLE session_model_usage ("
        "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
        "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
        "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
        "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
        "api_call_count INTEGER, task TEXT)"
    )
    return conn


def seed_text_store(
    folder: str,
    ddl: str,
    indexes: list[str],
    rows: list[tuple],
    sessions: list[tuple] | None = None,
    insert: str | None = None,
    encoding: str | None = None,
) -> Path:
    db = Path(folder) / "state.db"
    c = sqlite3.connect(db)
    if encoding:
        c.execute(f"PRAGMA encoding = '{encoding}'")  # fixed when the first table is created
    c.execute(ddl)
    for stmt in indexes:
        c.execute(stmt)
    if rows:
        c.executemany(insert or f"INSERT INTO messages VALUES ({','.join('?' * len(rows[0]))})", rows)
    if sessions is not None:
        c.execute("CREATE TABLE sessions (id TEXT, started_at TEXT)")
        c.executemany("INSERT INTO sessions VALUES (?,?)", sessions)
    c.commit()
    c.close()
    return db


def text_history(n: int, base: float = 1700000000.0) -> list[tuple]:
    return [("s_old", "user" if i % 2 == 0 else "assistant", str(base + i)) for i in range(n)]


def text_today(n: int, day_start: float, day_end: float, sessions: int = 31) -> list[tuple]:
    """Rows dated today, spread over the local day's real length: 82,800 to 90,000 seconds on a
    daylight-saving day, so never past `day_end`."""
    span = max(1, int(day_end - day_start))
    return [(f"s_t{i % sessions}", "user" if i % 2 == 0 else "assistant", str(day_start + (i % span))) for i in range(n)]


def text_nulls(n: int) -> list[tuple]:
    return [("s_null", "user" if i % 2 == 0 else "assistant", None) for i in range(n)]


def text_forms(x: float) -> list[str]:
    """Every float()-parsable spelling of epoch `x` the range check knows: plain, fixed-precision,
    scientific at every mantissa scale, millis, and sign / whitespace / leading-zero / underscore
    decorations. A spelling the timestamp index ranges fail to select would be a missed message."""
    out = {str(int(x)), repr(x), f"{x:.6f}", f"{x:.10f}", f"{x:.12e}", f"{x:.6E}"}
    for e in range(14):
        m = x / 10**e
        s = f"{m:.9f}".rstrip("0").rstrip(".")
        out.update({s + f"e{e}", s + f"E+{e:02d}", s + f"e-{e}", f"{m * 10**e:.12e}"})
        if float(m).is_integer():
            out.add(str(int(m)) + f"e{e}")
    xm = x * 1000
    out.update({str(int(xm)), repr(xm), f"{xm:.12e}", str(int(xm)) + ".25"})
    for b in list(out):
        out.update({" " + b, "\t" + b + "\n", "+" + b, b + " ", "0" + b, "000" + b})
        for run in re.finditer(r"\d+", b):
            if run.end() - run.start() >= 2:  # float() also accepts an underscore inside any digit run
                out.add(b[: run.start() + 1] + "_" + b[run.start() + 1 :])
        if b.isdigit():  # float() also accepts non-ASCII decimal digits, which sort after every ASCII string
            out.add(b.translate(str.maketrans("0123456789", "０１２３４５６７８９")))
            out.add(b.translate(str.maketrans("0123456789", "٠١٢٣٤٥٦٧٨٩")))
    for number in (str(int(x)), str(int(x * 1000))):  # an underscore after any digit; a short mantissa times a power of ten
        for k in range(1, len(number)):
            out.add(number[:k] + "_" + number[k:])
            out.update({number[:k] + f"e{len(number) - k}", number[:k] + f"E+{len(number) - k:02d}"})
    return sorted(out)


def random_text_form(rng: random.Random, x: float) -> str:
    """A random float()-parsable spelling of `x`: random mantissa scale and precision, exponent
    notation, sign, whitespace, leading zeros and underscores inside digit runs."""
    exp = len(str(int(x))) - rng.randint(1, 14)
    body = f"{x / 10 ** exp:.{rng.choice((0, 1, 3, 6, 9, 12))}f}"
    if "." in body and rng.random() < 0.6:
        body = body.rstrip("0").rstrip(".")
    if exp or rng.random() < 0.5:
        digits = str(abs(exp))
        body += rng.choice("eE") + rng.choice(("", "+", "+") if exp >= 0 else ("", "+", "-"))
        body += digits.zfill(2) if rng.random() < 0.4 else digits
    if rng.random() < 0.15:
        body = rng.choice((" ", "\t")) + body
    if rng.random() < 0.15:
        body += rng.choice((" ", "\n"))
    if rng.random() < 0.15:
        body = "+" + body.lstrip()
    if rng.random() < 0.15:
        body = rng.choice(("0", "00")) + body.lstrip("+ \t")
    out = ""
    for ch in body:
        if ch.isdigit() and out and out[-1].isdigit() and rng.random() < 0.08:
            out += "_"
        out += ch
    return out


# The index seeks of a 200-range window cost about 6,000 VM ops; the first 800 rows of a table
# scan cost 4,000. A statement capped here answers without scanning.
NO_SCAN_CAP = 12_000


def window_scan(conn, table: str, anchor: float, lo: float, hi: float, cap: int | None = None):
    """Build the in-window query of one TEXT-timestamped table the way scan_store() does and run
    it. Return `(shape, row, clauses, parameters)` with `shape` one of "ranged" (index seeks) or
    "lean" (whole table), and `row` the (in-window rows, user prompts among them) aggregate, or
    None when `cap` VM ops were not enough."""
    hu._register_sql_helpers(conn)
    hu._register_day_window(conn, anchor, lo, hi)
    clauses, params = hu._window_rows(
        table, "timestamp", None, hu._select_text_index(conn, table, "timestamp"), anchor, lo, hi
    )
    if cap is not None:
        conn.set_progress_handler(lambda: 1, cap)
    try:
        row = conn.execute(
            "SELECT COUNT(*) AS n, COALESCE(SUM(role = 'user'), 0) AS p FROM ("
            + " UNION ALL ".join(f"SELECT session_id, role {clause}" for clause in clauses) + ")",
            params,
        ).fetchone()
    finally:
        conn.set_progress_handler(None, 0)
    return ("ranged" if "INDEXED BY" in clauses[0] else "lean"), row, len(clauses), len(params)


# Decimal digits of four other scripts: Arabic-Indic, Mongolian, full-width and Brahmi (non-BMP).
OTHER_SCRIPT_DIGITS = tuple("".join(chr(start + i) for i in range(10)) for start in (0x0660, 0x1810, 0xFF10, 0x11066))


def mixed_script_forms(x: float) -> list[str]:
    """Spellings of epoch `x` with exactly one digit written in another script, at every digit
    position of the plain form and of every mantissa-exponent form. float() accepts them, and each
    sorts just past every ASCII string that shares its ASCII text in front of the swapped digit."""
    tables = [str.maketrans("0123456789", digits) for digits in OTHER_SCRIPT_DIGITS]
    bases = [str(int(x))]
    for e in range(14):
        mantissa = f"{x / 10 ** e:.9f}".rstrip("0").rstrip(".")
        bases += [mantissa + f"e{e}", f"{x * 1000 / 10 ** e:.9f}".rstrip("0").rstrip(".") + f"e{e}"]
    out = []
    for b in bases:
        out += [b[:k] + ch.translate(tables[k % len(tables)]) + b[k + 1 :] for k, ch in enumerate(b) if ch.isdigit()]
    return out


def run_all() -> int:
    now_dt = dt.datetime.now(dt.timezone.utc)
    today = now_dt.astimezone().date()
    yesterday = today - dt.timedelta(days=1)
    # Keep t_today <= now_dt even when the test suite runs before local noon,
    # since clean_epoch() enforces a 5-minute future clock-skew ceiling.
    t_today = max(hu.day_start_epoch(today) + 1.0, min(dt.datetime.combine(today, dt.time(12, 0)).timestamp(), now_dt.timestamp() - 60.0))
    t_yest = dt.datetime.combine(yesterday, dt.time(12, 0)).timestamp()

    print("#2: model row intersects message-day weights with row lifetime span")
    conn = make_memory_conn()
    conn.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?)", (t_yest,))
    conn.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?)", (t_today,))
    conn.execute(
        "INSERT INTO session_model_usage VALUES ('s1','A','nous','',100,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)",
        (t_yest, t_yest),
    )
    conn.execute(
        "INSERT INTO session_model_usage VALUES ('s1','B','nous','',20,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)",
        (t_today, t_today),
    )
    acc = hu.Accumulator()
    expect(hu.scan_store(conn, acc, today=today, now_epoch=now_dt.timestamp()), "scan_store recognized")
    expect(hu.round_scaled_tokens(acc.today_total_tokens_scaled) == 20, f"today_total_tokens == 20, got {hu.round_scaled_tokens(acc.today_total_tokens_scaled)}")
    expect("A" not in acc.today_tokens_by_model, "yesterday-only model A excluded from today")
    expect(hu.round_scaled_tokens(acc.today_tokens_by_model.get("B", 0)) == 20, "today-only model B gets full 20")
    conn.close()

    print("#10: post-truncation trim canonicalization and unified overflow bucket")
    conn = make_memory_conn()
    raw_provider = "a" * 31 + " suffix"
    conn.execute(
        "INSERT INTO session_model_usage VALUES ('s1','m',?,'',100,0,0,0,0,0.05,NULL,'estimated',?,?,1,NULL)",
        (raw_provider, t_today, t_today),
    )
    acc = hu.Accumulator()
    hu.scan_store(conn, acc, today=today, now_epoch=now_dt.timestamp())
    expect(set(acc.provider_tokens.keys()) == {"a" * 31}, "provider_tokens trims trailing space after truncation")
    expect(set(acc.provider_details.keys()) == set(acc.provider_tokens.keys()), "provider_details matches provider_tokens exactly")
    conn.close()

    print("#7 & #12: single accountingDate, exact 2^54 across fields, Int64 saturation marks truncated+saturated")
    orig_home = os.environ.get("HERMES_HOME")
    try:
        with tempfile.TemporaryDirectory() as td:
            db = Path(td) / "state.db"
            c = sqlite3.connect(db)
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            for i in range(2):
                c.execute(
                    "INSERT INTO session_model_usage VALUES (?,'m','nous','',?,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)",
                    (f"s{i}", 2**53, t_today, t_today),
                )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["accountingDate"] == hu.day_string(today), "accountingDate emitted for run")
            expect(rec["todayTotalTokens"] == 2**54, "2 rows x 2^53 -> exact 2^54 in todayTotalTokens")
            expect(rec["details"]["totals"]["tokens"] == 2**54, "2 rows x 2^53 -> exact 2^54 in details.totals.tokens")
            expect(rec["providerUsage"]["nous"]["tokens"] == 2**54, "2 rows x 2^53 -> exact 2^54 in providerUsage")
            expect(rec["modelUsage"]["m"]["inputTokens"] == 2**54, "2 rows x 2^53 -> exact 2^54 in modelUsage")
            expect(rec["details"]["saturated"] is False and rec["details"]["truncated"] is False, "2^54 is not saturated")

            c = sqlite3.connect(db)
            for i in range(2, 1024):
                c.execute(
                    "INSERT INTO session_model_usage VALUES (?,'m','nous','',?,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)",
                    (f"s{i}", 2**53, t_today, t_today),
                )
            c.commit()
            c.close()
            rec2 = hu.build_record(now=now_dt)
            expect(rec2["todayTotalTokens"] is None, "1024 x 2^53 saturates todayTotalTokens to null")
            expect(rec2["details"]["totals"]["tokens"] is None, "1024 x 2^53 saturates details.totals.tokens to null")
            expect(rec2["providerUsage"]["nous"]["tokens"] is None, "1024 x 2^53 saturates providerUsage tokens to null")
            expect(rec2["details"]["saturated"] is True and rec2["details"]["truncated"] is True, "saturation marks truncated+saturated")

        print("#26: today's user messages counted directly even for session started yesterday")
        conn = make_memory_conn()
        conn.execute("INSERT INTO sessions VALUES ('s1', ?, NULL, NULL)", (t_yest,))
        conn.execute("INSERT INTO messages VALUES ('s1', 'user', ?)", (t_today,))
        acc = hu.Accumulator()
        hu.scan_store(conn, acc, today=today, now_epoch=now_dt.timestamp())
        expect(acc.total_prompts == 1 and acc.today_prompts == 1, f"today_prompts == 1, got {acc.today_prompts}")
        expect(acc.today_sessions == 1, f"today_sessions == 1 via in-day message union, got {acc.today_sessions}")
        conn.close()

        print("#27: bounded interval fallback for 100 multi-decade rows completes quickly")
        conn = make_memory_conn()
        for i in range(100):
            conn.execute(
                "INSERT INTO session_model_usage VALUES (?,'m','nous','',1000,0,0,0,0,0.01,NULL,'estimated',0,?,1,NULL)",
                (f"s{i}", t_today),
            )
        t0 = time.monotonic()
        acc = hu.Accumulator()
        hu.scan_store(conn, acc, today=today, now_epoch=now_dt.timestamp())
        elapsed = time.monotonic() - t0
        expect(elapsed < 0.5, f"100 rows from epoch 0 completed in {elapsed*1000:.1f}ms (< 500ms)")
        conn.close()

        print("#28: relative HERMES_HOME works cleanly")
        with tempfile.TemporaryDirectory() as td:
            sub = Path(td) / "relprofile"
            sub.mkdir()
            c = sqlite3.connect(sub / "state.db")
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("INSERT INTO sessions VALUES ('s1', ?)", (t_today,))
            c.commit()
            c.close()
            proc = subprocess.run(
                [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--force"],
                cwd=td,
                env={**os.environ, "HERMES_HOME": "relprofile"},
                capture_output=True,
                text=True,
            )
            expect(proc.returncode == 0, f"relative HERMES_HOME exits 0 (stderr={proc.stderr.strip()})")
            if proc.returncode == 0:
                parsed = json.loads(proc.stdout)
                expect(parsed.get("hasLocalStats") is True and parsed.get("totalSessions") == 1, "relative HERMES_HOME parsed session")

        print("#29: unrelated schema is not treated as usable zero local stats")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE unrelated (x INT)")
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["hasLocalStats"] is False and rec["details"]["truncated"] is True, "unrelated table -> hasLocalStats=False, truncated=True")
            expect("todayTotalTokens" not in rec and "totalSessions" not in rec, "unavailable sections omitted, not zero")

        print("#30 & #31: empty profile dirs don't consume MAX_STORES; symlinks deduplicated by inode")
        with tempfile.TemporaryDirectory() as td:
            pdir = Path(td) / "profiles"
            pdir.mkdir()
            for i in range(35):
                (pdir / f"a_empty_{i:02d}").mkdir()
            real_dir = pdir / "z_real"
            real_dir.mkdir()
            c = sqlite3.connect(real_dir / "state.db")
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.commit()
            c.close()
            dup_dir = pdir / "z_dup"
            dup_dir.mkdir()
            os.symlink(real_dir / "state.db", dup_dir / "state.db")
            os.environ["HERMES_HOME"] = td
            acc = hu.Accumulator()
            found = hu.store_paths(acc)
            expect(len(found) == 1 and acc.truncated is False, f"found 1 deduplicated store with truncated=False (got {len(found)}, trunc={acc.truncated})")

        print("#32: invalid SQLite message-day contained instead of aborting")
        conn = make_memory_conn()
        d32_yest = hu.day_start_epoch(yesterday) + 43200.0
        d32_today = hu.day_start_epoch(today) + 43200.0
        d32_now = d32_today + 3600.0
        conn.execute("INSERT INTO messages VALUES ('s1', 'assistant', -62167219200)")
        conn.execute(
            "INSERT INTO session_model_usage VALUES ('s1','m','nous','',100,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)",
            (d32_yest, d32_today),
        )
        acc = hu.Accumulator()
        hu.scan_store(conn, acc, today=today, now_epoch=d32_now)
        expect(hu.round_scaled_tokens(acc.today_total_tokens_scaled) == 50 and acc.truncated is True, "invalid message day falls back to row times and marks truncated")
        conn.close()

        print("#33: deduplicated session IDs and partial-session discard at MAX_DAY_GROUPS")
        conn = make_memory_conn()
        for i in range(5):
            conn.execute("INSERT INTO messages VALUES (?, 'assistant', ?)", (f"s{i}", t_yest))
            conn.execute("INSERT INTO messages VALUES (?, 'assistant', ?)", (f"s{i}", t_today))
        orig_cap = hu.MAX_DAY_GROUPS
        hu.MAX_DAY_GROUPS = 5
        try:
            acc = hu.Accumulator()
            w = hu.message_day_weights(conn, ["s0", "s0", "s1", "s2", "s3", "s4"], acc)
            expect("s0" in w and "s1" in w and "s2" not in w and acc.truncated is True,
                   f"duplicate s0 deduplicated and partial s2 discarded at cap (keys={sorted(w.keys())})")
        finally:
            hu.MAX_DAY_GROUPS = orig_cap
        conn.close()

        print("#34: single read-only transaction snapshot across WAL concurrent write")
        with tempfile.TemporaryDirectory() as td:
            db = Path(td) / "state.db"
            wconn = sqlite3.connect(db, isolation_level=None)
            wconn.execute("PRAGMA journal_mode = WAL")
            wconn.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            rconn = hu.connect(db)
            rconn.execute("BEGIN")
            c1 = rconn.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]
            wconn.execute("INSERT INTO sessions VALUES ('s1', ?)", (t_today,))
            c2 = rconn.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]
            rconn.execute("ROLLBACK")
            c3 = rconn.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]
            rconn.close()
            wconn.close()
            expect((c1, c2, c3) == (0, 0, 1), f"read snapshot pinned across concurrent WAL write {(c1, c2, c3)}")

        print("#35: activeDays uses union size of session_days and usage days")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("INSERT INTO sessions VALUES ('s1', ?)", (t_yest,))
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m','nous','',10,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)",
                (t_today, t_today),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["activeDays"] == 2 and len(rec["activeDates"]) == 2, "activeDays == 2 (union of yesterday session + today usage)")

        print("#45: undated usage row stays in history without fabricating today activity")
        conn = make_memory_conn()
        conn.execute(
            "INSERT INTO session_model_usage VALUES ('s1','m','nous','',42,0,0,0,0,0.01,NULL,'estimated',NULL,NULL,1,NULL)"
        )
        acc = hu.Accumulator()
        hu.scan_store(conn, acc, today=today, now_epoch=now_dt.timestamp())
        expect(hu.round_scaled_tokens(acc.today_total_tokens_scaled) == 0, "undated row contributes 0 to today")
        expect(acc.details["tokens"] == 42 and acc.truncated is True, "undated row kept in history and marks coverage incomplete")
        conn.close()

        print("#46: missing schema token component columns stay null (not zero)")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE session_model_usage (session_id TEXT, model TEXT, input_tokens INTEGER, first_seen REAL, last_seen REAL)")
            c.execute("INSERT INTO session_model_usage VALUES ('s1','m',18,?,?)", (t_today, t_today))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            mu = rec["modelUsage"]["m"]
            expect(
                mu["inputTokens"] == 18
                and mu["outputTokens"] is None
                and mu["cacheReadInputTokens"] is None
                and mu["cacheCreationInputTokens"] is None,
                f"missing component columns preserved as null: {mu}",
            )

        print("#47: Hamilton largest-remainder allocation reconciles todayTokensByModel with todayTotalTokens")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.execute("INSERT INTO messages VALUES ('s1','assistant',?)", (t_yest,))
            c.execute("INSERT INTO messages VALUES ('s1','assistant',?)", (t_today,))
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s1','A','nous','',1,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)", (t_yest, t_today))
            c.execute("INSERT INTO session_model_usage VALUES ('s1','B','nous','',1,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)", (t_yest, t_today))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["todayTotalTokens"] == 1, f"todayTotalTokens == 1, got {rec['todayTotalTokens']}")
            expect(
                sum(rec["todayTokensByModel"].values()) == rec["todayTotalTokens"],
                f"todayTokensByModel sum reconciles with todayTotalTokens: {rec['todayTokensByModel']}",
            )

        print("R2 #3: bounded fixed-point shares scale fast on 10,000 rows with distinct midnight-crossing spans")
        conn = make_memory_conn()
        midnight = dt.datetime.combine(today, dt.time.min).timestamp()
        conn.executemany(
            "INSERT INTO session_model_usage VALUES (?,'m','nous','',100,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)",
            [(f"s{i}", midnight - 100.0 - i * 0.0013, midnight + 100.0 + i * 0.0029) for i in range(10000)],
        )
        t0 = time.monotonic()
        acc = hu.Accumulator()
        hu.scan_store(conn, acc, today=today, now_epoch=now_dt.timestamp())
        elapsed = time.monotonic() - t0
        expect(elapsed < 1.5, f"R2 #3: 10,000 distinct subsecond spans completed in {elapsed:.3f}s (< 1.5s)")
        conn.close()

        print("R2 #6: serialize_record payload fallback reconciles todayTokensByModel and sets truncated=True")
        big_models = {f"model-{'x' * 90}-{i:02d}": 10 for i in range(64)}
        big_record = {
            "schemaVersion": 1,
            "id": "hermes",
            "name": "Hermes Agent",
            "todayTotalTokens": 640,
            "todayTokensByModel": dict(big_models),
            "modelUsage": {
                k: {"inputTokens": 10, "outputTokens": 0, "cacheReadInputTokens": 0, "cacheCreationInputTokens": 0}
                for k in big_models
            },
            "activeDates": ["2026-01-01"] * 365,
            "details": {
                "truncated": False,
                "totals": {"tokens": 640},
                "providers": {f"p-{i}": {"rows": 1, "note": "z" * 4000} for i in range(60)},
                "tasks": {},
            },
        }
        payload = hu.serialize_record(big_record)
        parsed_big = json.loads(payload)
        expect(len(payload.encode("utf-8")) <= hu.MAX_RECORD_BYTES, "R2 #6: serialized payload within 256 KiB")
        expect(parsed_big["details"]["truncated"] is True, "R2 #6: degradation flags details.truncated=True")
        if "todayTokensByModel" in parsed_big:
            expect(
                sum(parsed_big["todayTokensByModel"].values()) == 640,
                f"R2 #6: folded todayTokensByModel reconciles with 640 (got {sum(parsed_big['todayTokensByModel'].values())})",
            )
        else:
            expect(True, "R2 #6: stage-2 omitted todayTokensByModel cleanly rather than mis-reconciling")

        print("R2 #7: invalid grouped dates consume budget so partial session is discarded at cap")
        conn = make_memory_conn()
        d_m2 = dt.datetime.combine(today - dt.timedelta(days=2), dt.time(12, 0)).timestamp()
        conn.execute("INSERT INTO messages VALUES ('s1', 'assistant', -62167219200)")  # invalid date
        conn.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?)", (d_m2,))
        conn.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?)", (t_yest,))
        conn.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?)", (t_today,))
        orig_cap = hu.MAX_DAY_GROUPS
        hu.MAX_DAY_GROUPS = 2
        try:
            acc = hu.Accumulator()
            w = hu.message_day_weights(conn, ["s1"], acc)
            expect("s1" not in w and acc.truncated is True, f"R2 #7: partial s1 discarded when invalid date consumes cap ({w})")
        finally:
            hu.MAX_DAY_GROUPS = orig_cap
        conn.close()

        print("R2 #8: mixed null/non-null rows for one model preserve partialComponents + truncated=True")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s1','m','nous','',18,NULL,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)", (t_today, t_today))
            c.execute("INSERT INTO session_model_usage VALUES ('s2','m','nous','',0,4,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)", (t_today, t_today))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            mu = rec["modelUsage"]["m"]
            expect(mu["inputTokens"] == 18 and mu["outputTokens"] == 4, "R2 #8: observed subtotals kept")
            expect(mu.get("partialComponents") == ["outputTokens"], f"R2 #8: partialComponents reports outputTokens ({mu})")
            expect(rec["details"]["truncated"] is True, "R2 #8: partial model marks details.truncated=True")

        print("R2 #10: cost-only usage schema does not fabricate zero token totals")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, estimated_cost_usd REAL,"
                "cost_status TEXT, first_seen REAL, last_seen REAL)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s1','m','nous',0.03,'estimated',?,?)", (t_today, t_today))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["hasLocalStats"] is True, "R2 #10: cost-only store still recognized")
            expect(abs(rec["details"]["totals"]["estimatedUsd"] - 0.03) < 1e-6, "R2 #10: cost 0.03 preserved")
            expect(rec["details"]["totals"]["tokens"] is None, "R2 #10: details.totals.tokens is None (not 0)")
            expect(rec["providerUsage"]["nous"]["tokens"] is None, "R2 #10: provider tokens is None (not 0)")
            expect("todayTotalTokens" not in rec, "R2 #10: todayTotalTokens omitted when no token counters observed")

        print("R2 #11: extreme dates (0001-01-01 and 9999-12-31) never raise OverflowError")
        merged_ext = hu.merge_date_intervals([(dt.date.min, dt.date.min), (dt.date.max, dt.date.max)])
        tail_ext = hu.tail_dates_from_intervals(merged_ext, 10)
        expect(tail_ext == ["0001-01-01", "9999-12-31"], f"R2 #11: extreme dates handled safely: {tail_ext}")

        print("R2 #12: connect() never creates a missing database file")
        with tempfile.TemporaryDirectory() as td:
            missing_db = Path(td) / "vanished.db"
            raised = False
            try:
                hu.connect(missing_db)
            except (OSError, sqlite3.Error):
                raised = True
            expect(raised and not missing_db.exists(), "R2 #12: missing store rejected without creating file")

        print("R2 #14: relative HERMES_HOME with symlink + '..' traverses symlink before '..'")
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            (td_p / "expected" / "nested").mkdir(parents=True)
            c = sqlite3.connect(td_p / "expected" / "state.db")
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("INSERT INTO sessions VALUES ('s1', ?)", (t_today,))
            c.commit()
            c.close()
            (td_p / "linkdir").mkdir()
            os.symlink(td_p / "expected" / "nested", td_p / "linkdir" / "alias")
            proc = subprocess.run(
                [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--force"],
                cwd=td,
                env={**os.environ, "HERMES_HOME": "linkdir/alias/.."},
                capture_output=True,
                text=True,
            )
            expect(proc.returncode == 0, f"R2 #14: symlink/.. HERMES_HOME exits 0 (stderr={proc.stderr.strip()})")
            if proc.returncode == 0:
                r14 = json.loads(proc.stdout)
                expect(r14.get("hasLocalStats") is True and r14.get("totalSessions") == 1, "R2 #14: found expected/state.db via symlink/..")

        print("R2 #15: undated usage row with today's assistant message uses message-day evidence")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.execute("INSERT INTO messages VALUES ('s-undated', 'assistant', ?)", (t_today,))
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s-undated','m','nous','',42,0,0,0,0,0.01,NULL,'estimated',NULL,NULL,1,NULL)")
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["todayTotalTokens"] == 42 and rec["details"]["truncated"] is False,
                   f"R2 #15: undated row recovered today=42 via message evidence (got {rec.get('todayTotalTokens')}, trunc={rec['details']['truncated']})")

        print("R3 #2: 20,000 undated usage rows x 2,000 message-day groups stays fast (O(rows + groups))")
        conn = make_memory_conn()
        # Create 2,000 distinct valid assistant message days (within 1970..today)
        base_day = today - dt.timedelta(days=1999)
        r3_2_now = dt.datetime.combine(today, dt.time(18, 0)).timestamp()
        conn.executemany(
            "INSERT INTO messages VALUES ('s-huge', 'assistant', ?)",
            [(dt.datetime.combine(base_day + dt.timedelta(days=i), dt.time(12, 0)).timestamp(),) for i in range(2000)],
        )
        conn.executemany(
            "INSERT INTO session_model_usage VALUES ('s-huge','m','nous','',10,0,0,0,0,0.0,NULL,'estimated',NULL,NULL,1,NULL)",
            [() for _ in range(20000)],
        )
        t0 = time.monotonic()
        acc = hu.Accumulator()
        hu.scan_store(conn, acc, today=today, now_epoch=r3_2_now)
        elapsed = time.monotonic() - t0
        expect(elapsed < 1.5, f"R3 #2: 20,000 undated rows x 2,000 groups finished in {elapsed:.3f}s (< 1.5s)")
        expect(hu.round_scaled_tokens(acc.today_total_tokens_scaled) == 100, f"R3 #2: 200,000 / 2,000 == 100 today tokens, got {hu.round_scaled_tokens(acc.today_total_tokens_scaled)}")
        conn.close()

        print("R3 #3: mixed observed-token yesterday + cost-only today marks today unavailable and qualifies history/provider")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s1','mA','nous','',22,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)", (t_yest, t_yest))
            c.execute("INSERT INTO session_model_usage VALUES ('s2','mB','nous','',NULL,NULL,NULL,NULL,NULL,0.03,NULL,'estimated',?,?,1,NULL)", (t_today, t_today))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect("todayTotalTokens" not in rec, f"R3 #3: cost-only today omits todayTotalTokens (got {rec.get('todayTotalTokens')})")
            today_bar = [d for d in rec["recentDays"] if d["date"] == hu.day_string(today)][0]
            yest_bar = [d for d in rec["recentDays"] if d["date"] == hu.day_string(yesterday)][0]
            expect(today_bar["messageCount"] is None, f"R3 #3: cost-only today bar is None (got {today_bar})")
            expect(yest_bar["messageCount"] == 22, f"R3 #3: yesterday bar preserves 22 (got {yest_bar})")
            expect(rec["details"]["totals"]["tokens"] == 22 and rec["details"]["totals"].get("partialTokens") is True,
                   f"R3 #3: details.totals marks partialTokens=True ({rec['details']['totals']})")
            expect(rec["providerUsage"]["nous"]["tokens"] == 22 and rec["providerUsage"]["nous"].get("tokensPartial") is True,
                   f"R3 #3: providerUsage marks tokensPartial=True ({rec['providerUsage']['nous']})")
            expect(rec["details"]["truncated"] is True, "R3 #3: mixed missing-token store marks details.truncated=True")

        print("R3 #4: undated fallback rejects far-future assistant message timestamps (2099-01-01)")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            t_2099 = dt.datetime(2099, 1, 1, 12, 0, tzinfo=dt.timezone.utc).timestamp()
            c.execute("INSERT INTO messages VALUES ('s-fut', 'assistant', ?)", (t_today,))
            c.execute("INSERT INTO messages VALUES ('s-fut', 'assistant', ?)", (t_2099,))
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s-fut','m','nous','',42,0,0,0,0,0.01,NULL,'estimated',NULL,NULL,1,NULL)")
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["todayTotalTokens"] == 42, f"R3 #4: future 2099 message excluded so all 42 tokens go to today (got {rec.get('todayTotalTokens')})")
            expect("2099-01-01" not in rec["activeDates"], f"R3 #4: 2099-01-01 not listed as active date ({rec['activeDates']})")
            expect(rec["details"]["truncated"] is True, "R3 #4: excluded future group flags details.truncated=True")

        print("R4 #2 + R5 #4 + R6 #3: deferred undated apportionment exceeds MAX_MODELS and stays deterministic across PYTHONHASHSEED with pinned clock")
        with tempfile.TemporaryDirectory() as td:
            pinned_now = dt.datetime(2026, 6, 15, 12, 0, 0, tzinfo=dt.timezone.utc)
            pinned_ts = pinned_now.timestamp()
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.execute("INSERT INTO messages VALUES ('s-small', 'assistant', ?)", (pinned_ts,))
            c.execute("INSERT INTO messages VALUES ('s-big', 'assistant', ?)", (pinned_ts,))
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            # 68 small models + 1 large model = 69 > MAX_MODELS (64) so overflow fold executes!
            for i in range(68):
                c.execute(
                    "INSERT INTO session_model_usage VALUES ('s-small',?,'nous','',1,0,0,0,0,0.0,NULL,'estimated',NULL,NULL,1,NULL)",
                    (f"tiny-{i:02d}",),
                )
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s-big','mega-model','nous','',10000,0,0,0,0,0.0,NULL,'estimated',NULL,NULL,1,NULL)"
            )
            c.commit()
            c.close()
            # Run without -I so PYTHONHASHSEED is honored, and pass explicit pinned now so
            # crossing local midnight between child invocations can never compare different days (R6 #3).
            child_runner = (
                "import datetime as dt, importlib.util, json, sys; "
                "spec = importlib.util.spec_from_file_location('hu', sys.argv[1]); "
                "hu = importlib.util.module_from_spec(spec); "
                "spec.loader.exec_module(hu); "
                "rec = hu.build_record(now=dt.datetime.fromisoformat(sys.argv[2])); "
                "print(json.dumps(rec))"
            )
            out_a = json.loads(subprocess.check_output(
                [sys.executable, "-B", "-c", child_runner, str(COLLECTOR_PATH), pinned_now.isoformat()],
                env={**os.environ, "HERMES_HOME": td, "PYTHONHASHSEED": "1"},
                text=True,
            ))
            out_b = json.loads(subprocess.check_output(
                [sys.executable, "-B", "-c", child_runner, str(COLLECTOR_PATH), pinned_now.isoformat()],
                env={**os.environ, "HERMES_HOME": td, "PYTHONHASHSEED": "42"},
                text=True,
            ))
            tbm = out_a["todayTokensByModel"]
            expect(out_a["accountingDate"] == out_b["accountingDate"] == hu.day_string(pinned_now.astimezone().date()),
                   f"R6 #3: both seeded children share pinned accountingDate ({out_a['accountingDate']} vs {out_b['accountingDate']})")
            expect(tbm == out_b["todayTokensByModel"],
                   "R5 #4: todayTokensByModel identical across PYTHONHASHSEED=1 and 42")
            expect(len(tbm) == hu.MAX_MODELS,
                   f"R5 #4: overflow fold caps to MAX_MODELS={hu.MAX_MODELS} (got {len(tbm)})")
            expect(tbm.get("mega-model") == 10000,
                   f"R5 #4: 10,000-token undated model stays named over 68 1-token models ({tbm.get('mega-model')})")
            expect(tbm.get("other") == 6,
                   f"R5 #4: 6 overflow 1-token models folded into 'other' (got {tbm.get('other')})")
            expect(sum(tbm.values()) == out_a["todayTotalTokens"] == 10068,
                   "R5 #4: folded undated breakdown reconciles exactly with todayTotalTokens=10068")

        print("R5 #2: fallback span floor uses exact epoch ratio (sub-microsecond partial share floors to 7,999, not 8,000)")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            mid = dt.datetime.combine(today, dt.time.min).timestamp()
            # Span: 1.0000012s before midnight to 2.0000017s after midnight -> true today share ~7999.999046
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',12000,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)",
                (mid - 1.0000012, mid + 2.0000017),
            )
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s2','m2','nous','',NULL,NULL,NULL,NULL,NULL,0.03,NULL,'estimated',?,?,1,NULL)",
                (t_today, t_today),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            today_bar = [d for d in rec["recentDays"] if d["date"] == hu.day_string(today)][0]
            expect(rec["todayTotalTokens"] == 7999 and rec.get("todayTokensPartial") is True,
                   f"R5 #2: exact epoch floor emits 7999 for ~7999.999046 partial share (got {rec.get('todayTotalTokens')})")
            expect(today_bar["messageCount"] == 7999 and today_bar.get("partial") is True,
                   f"R5 #2: partial today bar emits 7999 (got {today_bar})")

        print("R5 #3: valid numeric-text timestamps accepted in TEXT-affinity columns; malformed text rejected")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE sessions (id TEXT, started_at TEXT)")
            c.execute("INSERT INTO sessions VALUES ('s-txt', ?)", (str(t_yest),))
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp TEXT)")
            c.execute("INSERT INTO messages VALUES ('s-txt', 'assistant', ?)", (str(t_today),))
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s-txt','m','nous','',42,0,0,0,0,0.01,NULL,'estimated',NULL,NULL,1,NULL)")
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["todayTotalTokens"] == 42, f"R5 #3: numeric-text message timestamp attributes 42 tokens (got {rec.get('todayTotalTokens')})")
            expect(hu.day_string(yesterday) in rec["activeDates"], f"R5 #3: numeric-text started_at retains yesterday active date ({rec['activeDates']})")
            expect(rec["details"]["truncated"] is False, "R5 #3: valid numeric-text timestamps do not mark truncated")

            # Malformed text timestamp must NOT be cast to 0 (1970-01-01); must be rejected + mark truncated!
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("INSERT INTO sessions VALUES ('s-mal', 'not-a-number')")
            c.commit()
            c.close()
            rec2 = hu.build_record(now=now_dt)
            expect("1970-01-01" not in rec2["activeDates"] and rec2["details"]["truncated"] is True,
                   f"R5 #3: malformed text rejected (no 1970-01-01) and marks truncated ({rec2['activeDates']}, trunc={rec2['details']['truncated']})")

        print("R4 #3: partial daily share floors conservatively (1,499.5 -> 1,499, not 1,500)")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?)", (t_yest,))
            c.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?)", (t_today,))
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s1','m1','nous','',2999,0,0,0,0,0.01,NULL,'estimated',?,?,1,NULL)", (t_yest, t_today))
            c.execute("INSERT INTO session_model_usage VALUES ('s2','m2','nous','',NULL,NULL,NULL,NULL,NULL,0.03,NULL,'estimated',?,?,1,NULL)", (t_today, t_today))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            today_bar = [d for d in rec["recentDays"] if d["date"] == hu.day_string(today)][0]
            yest_bar = [d for d in rec["recentDays"] if d["date"] == hu.day_string(yesterday)][0]
            expect(rec["todayTotalTokens"] == 1499 and rec.get("todayTokensPartial") is True,
                   f"R4 #3: partial today floors 1499.5 -> 1499 (got {rec.get('todayTotalTokens')})")
            expect(today_bar["messageCount"] == 1499 and today_bar.get("partial") is True,
                   f"R4 #3: partial today bar floors 1499.5 -> 1499 (got {today_bar})")
            expect(yest_bar["messageCount"] == 1500 and "partial" not in yest_bar,
                   f"R4 #3: complete yesterday bar retains nearest rounding 1500 (got {yest_bar})")
            expect(sum(rec["todayTokensByModel"].values()) == 1499,
                   f"R4 #3: partial todayTokensByModel reconciles with floored 1499 ({rec['todayTokensByModel']})")

        print("R4 #4: assistant message 35h in future rejected by exact +24h epoch cutoff even on same calendar date")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            # Fixed local reference at 12:00 so +35h is 23:00 tomorrow (same date as +24h = 12:00 tomorrow!)
            ref_local = dt.datetime.combine(today, dt.time(12, 0)).astimezone()
            ref_epoch = ref_local.timestamp()
            c.execute("INSERT INTO messages VALUES ('s-35h', 'assistant', ?)", (ref_epoch,))
            c.execute("INSERT INTO messages VALUES ('s-35h', 'assistant', ?)", (ref_epoch + 35 * 3600,))
            c.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            c.execute("INSERT INTO session_model_usage VALUES ('s-35h','m','nous','',42,0,0,0,0,0.01,NULL,'estimated',NULL,NULL,1,NULL)")
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=ref_local.astimezone(dt.timezone.utc))
            expect(rec["todayTotalTokens"] == 42, f"R4 #4: +35h message excluded so all 42 tokens go to today (got {rec.get('todayTotalTokens')})")
            expect(rec["details"]["truncated"] is True, "R4 #4: excluded +35h message marks details.truncated=True")

        print("R4 #5: invalid non-null sessions.started_at (1e15 -> SQLite NULL date) marks truncated=True")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("INSERT INTO sessions VALUES ('s-bad', 1e15)")
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec = hu.build_record(now=now_dt)
            expect(rec["totalSessions"] == 1 and rec["activeDays"] == 0, "R4 #5: session counted with 0 valid active days")
            expect(rec["details"]["truncated"] is True, "R4 #5: invalid non-null started_at (1e15) marks details.truncated=True")

        print("R6 #1: daily session and prompt counts normalize REAL millis & scientific-notation TEXT across all query branches")
        ref_utc = dt.datetime(2026, 6, 15, 12, 0, 0, tzinfo=dt.timezone.utc)
        ref_day = ref_utc.astimezone().date()
        ref_ts = ref_utc.timestamp()
        for label, ts_val, col_type in [
            ("REAL millis", ref_ts * 1000.0, "REAL"),
            ("scientific TEXT seconds", f"{ref_ts:.12e}", "TEXT"),
            ("scientific TEXT millis", f"{ref_ts * 1000.0:.15e}", "TEXT"),
        ]:
            # Branch 1: both sessions + messages (with deduplication on same session ID + _compressed_summary filter)
            with tempfile.TemporaryDirectory() as td:
                c = sqlite3.connect(Path(td) / "state.db")
                c.execute(f"CREATE TABLE sessions (id TEXT, started_at {col_type}, last_activity_at {col_type})")
                c.execute("INSERT INTO sessions VALUES ('s1', ?, ?)", (ts_val, ts_val))
                c.execute(f"CREATE TABLE messages (session_id TEXT, role TEXT, timestamp {col_type}, _compressed_summary INTEGER)")
                c.execute("INSERT INTO messages VALUES ('s1', 'user', ?, 0)", (ts_val,))
                c.execute("INSERT INTO messages VALUES ('s1', 'user', ?, 1)", (ts_val,))  # compressed summary must stay excluded
                c.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?, 0)", (ts_val,))
                c.execute(
                    "CREATE TABLE session_model_usage ("
                    "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                    "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                    "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                    "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                    "api_call_count INTEGER, task TEXT)"
                )
                c.execute("INSERT INTO session_model_usage VALUES ('s1','m','nous','',42,0,0,0,0,0.01,NULL,'estimated',NULL,NULL,1,NULL)")
                c.commit()
                c.close()
                os.environ["HERMES_HOME"] = td
                rec = hu.build_record(now=ref_utc)
                expect(
                    rec["todaySessions"] == 1
                    and rec["todayPrompts"] == 1
                    and rec["todayTotalTokens"] == 42
                    and hu.day_string(ref_day) in rec["activeDates"]
                    and rec["details"]["truncated"] is False,
                    f"R6 #1 ({label}, both tables): sessions=1, prompts=1, tokens=42, activeDate, truncated=False "
                    f"(got s={rec.get('todaySessions')}, p={rec.get('todayPrompts')}, t={rec.get('todayTotalTokens')}, trunc={rec['details']['truncated']})",
                )

            # Branch 2: sessions-only table
            with tempfile.TemporaryDirectory() as td:
                c = sqlite3.connect(Path(td) / "state.db")
                c.execute(f"CREATE TABLE sessions (id TEXT, started_at {col_type})")
                c.execute("INSERT INTO sessions VALUES ('s1', ?)", (ts_val,))
                c.commit()
                c.close()
                os.environ["HERMES_HOME"] = td
                rec = hu.build_record(now=ref_utc)
                expect(rec["todaySessions"] == 1 and rec["details"]["truncated"] is False,
                       f"R6 #1 ({label}, sessions-only): todaySessions=1 (got {rec.get('todaySessions')})")

            # Branch 3: messages-only table (with DISTINCT session deduplication)
            with tempfile.TemporaryDirectory() as td:
                c = sqlite3.connect(Path(td) / "state.db")
                c.execute(f"CREATE TABLE messages (session_id TEXT, role TEXT, timestamp {col_type})")
                c.execute("INSERT INTO messages VALUES ('s1', 'user', ?)", (ts_val,))
                c.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?)", (ts_val,))
                c.commit()
                c.close()
                os.environ["HERMES_HOME"] = td
                rec = hu.build_record(now=ref_utc)
                expect(rec["todaySessions"] == 1 and rec["todayPrompts"] == 1 and rec["details"]["truncated"] is False,
                       f"R6 #1 ({label}, messages-only): todaySessions=1, todayPrompts=1 (got s={rec.get('todaySessions')}, p={rec.get('todayPrompts')})")

        print("R6 #2: exact integer binary-ratio span attribution matches ties-to-even and scales well within 30s deadline")
        mid_ref = hu.day_start_epoch(ref_day)
        recent_start_ref = ref_day - dt.timedelta(days=hu.WEEK_DAYS - 1)
        bounds_ref = hu._precompute_recent_bounds(recent_start_ref, ref_day)
        # Exact 0.5 tie on scaled units: span [-1, +1] around midnight with total=1 -> exact 500,000.0 (even)
        # Span [-1, +3] around midnight with total=1 -> 1/4 = 250,000 and 3/4 = 750,000
        # Span [-1, +7] around midnight with total=1 -> 1/8 = 125,000; span [-1, +1] with total=3 on 1/2^1 -> exact ties-to-even test via 1/(2*SHARE_SCALE):
        tie_even = hu._attribute_row_span_recent(mid_ref - 1.0, mid_ref + 1.0, ref_day - dt.timedelta(days=1), ref_day, 1, recent_start_ref, ref_day, recent_bounds_info=bounds_ref)
        expect(tie_even == [(ref_day - dt.timedelta(days=1), 500_000, 500_000), (ref_day, 500_000, 500_000)],
               f"R6 #2: exact half-day split emits 500,000/500,000 (got {tie_even})")
        # Ties-to-even on exact half of 1 scaled unit: denominator = 4_000_000 (2^2 * 10^6), numerator = 1 * 10^6 -> 0.25;
        # denominator = 2_000_000 with total=1 -> 0.5 -> ties to even 0; total=3 -> 1.5 -> ties to even 2!
        tie_end_day = dt.date.fromtimestamp(mid_ref + 1_999_999.0)
        tie_0 = hu._attribute_row_span_recent(mid_ref - 1.0, mid_ref + 1_999_999.0, ref_day - dt.timedelta(days=1), tie_end_day, 1, recent_start_ref, ref_day, recent_bounds_info=bounds_ref)
        tie_1 = hu._attribute_row_span_recent(mid_ref - 1.0, mid_ref + 1_999_999.0, ref_day - dt.timedelta(days=1), tie_end_day, 3, recent_start_ref, ref_day, recent_bounds_info=bounds_ref)
        expect(tie_0[0] == (ref_day - dt.timedelta(days=1), 0, 0) and tie_1[0] == (ref_day - dt.timedelta(days=1), 2, 1),
               f"R6 #2: exact half ties-to-even (0.5->0, 1.5->2) and floor (0, 1) verified (got {tie_0[0]}, {tie_1[0]})")

        # Throughput probe: 20,000 rows spanning all 7 recent days must complete well under 30s / 32 stores (~0.93s/store)
        conn_perf = sqlite3.connect(":memory:")
        conn_perf.row_factory = sqlite3.Row
        conn_perf.execute(
            "CREATE TABLE session_model_usage ("
            "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
            "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
            "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
            "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
            "api_call_count INTEGER, task TEXT)"
        )
        p_t0 = hu.day_start_epoch(recent_start_ref) + 1.123456
        p_t1 = hu.day_start_epoch(ref_day) + 3600.654321
        conn_perf.executemany(
            "INSERT INTO session_model_usage VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            [
                (f"s{i}", f"m{i % 4}", "nous", "", 1000, 200, 50, 10, 0, 0.01, None, "estimated", p_t0 + i * 0.000123, p_t1 + i * 0.000456, 1, None)
                for i in range(20000)
            ],
        )
        conn_perf.commit()
        acc_perf = hu.Accumulator()
        t_perf = time.monotonic()
        hu.scan_store(conn_perf, acc_perf, today=ref_day, now_epoch=ref_ts)
        perf_elapsed = time.monotonic() - t_perf
        conn_perf.close()
        expect(perf_elapsed < 0.90 and acc_perf.truncated is False,
               f"R6 #2: 20,000 7-day-spanning rows scanned in {perf_elapsed:.3f}s (< 0.90s -> < 28.8s for 32 stores), truncated={acc_perf.truncated}")

        print("R7 #1: active-interval compaction batches by pending count even with >4,096 disjoint intervals")
        orig_merge = hu.merge_date_intervals
        merge_calls = {"n": 0}

        def _counted_merge(intervals):
            merge_calls["n"] += 1
            return orig_merge(intervals)

        hu.merge_date_intervals = _counted_merge
        try:
            conn_disjoint = sqlite3.connect(":memory:")
            conn_disjoint.row_factory = sqlite3.Row
            conn_disjoint.execute(
                "CREATE TABLE session_model_usage ("
                "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
                "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
                "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
                "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
                "api_call_count INTEGER, task TEXT)"
            )
            disjoint_rows = []
            for i in range(4100):
                d = ref_day - dt.timedelta(days=2 * i)
                ts_d = hu.day_start_epoch(d) + 3600.0
                disjoint_rows.append((f"s{i}", "m1", "nous", "", 10, 0, 0, 0, 0, 0.0, None, "estimated", ts_d, ts_d, 1, None))
            older_ts = hu.day_start_epoch(ref_day - dt.timedelta(days=9000)) + 3600.0
            for i in range(15900):
                disjoint_rows.append((f"so{i}", "m1", "nous", "", 10, 0, 0, 0, 0, 0.0, None, "estimated", older_ts, older_ts, 1, None))
            conn_disjoint.executemany(
                "INSERT INTO session_model_usage VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                disjoint_rows,
            )
            conn_disjoint.commit()
            acc_disj = hu.Accumulator()
            t_disj = time.monotonic()
            hu.scan_store(conn_disjoint, acc_disj, today=ref_day, now_epoch=ref_ts)
            disj_elapsed = time.monotonic() - t_disj
            conn_disjoint.close()
            merged_disj = orig_merge(acc_disj.active_intervals)
            expect(merge_calls["n"] <= 10 and disj_elapsed < 1.5,
                   f"R7 #1: 20k rows with 4,101 disjoint dates compacted {merge_calls['n']}x in {disj_elapsed:.3f}s")
            expect(len(merged_disj) == 4101 and acc_disj.truncated is False,
                   f"R7 #1: exact union preserves all 4,101 disjoint active days (got {len(merged_disj)}, trunc={acc_disj.truncated})")
        finally:
            hu.merge_date_intervals = orig_merge

        print("R7 #2 + R8 #4: indexed messages timestamp & (role, timestamp) with genuine TEXT scientific-notation row stay within 5M VM-op budget")
        with tempfile.TemporaryDirectory() as td:
            db_big = Path(td) / "state.db"
            c = sqlite3.connect(db_big)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("INSERT INTO sessions VALUES ('s_old', ?)", (1700000000.0,))
            c.execute("INSERT INTO sessions VALUES ('s_today', ?)", (ref_ts,))
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL, _compressed_summary INTEGER)")
            c.execute("CREATE INDEX idx_ts ON messages(timestamp)")
            c.execute("CREATE INDEX idx_role_ts ON messages(role, timestamp)")
            c.execute("CREATE INDEX idx_expr_ignore ON messages(lower(role), timestamp)")
            base_old = 1700000000.0
            raw_sci = f"{ref_ts:.12e}"
            sci_text_val = raw_sci[:6] + "_" + raw_sci[6:]  # accepted by clean_epoch(), retained as TEXT by SQLite REAL affinity (R8 #4)
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", base_old + i, 0) for i in range(800000)]
            mrows.append(("s_today", "user", ref_ts, 0))
            mrows.append(("s_today_ms", "user", ref_ts * 1000.0, 0))
            mrows.append(("s_today_txt", "user", sci_text_val, 0))
            mrows.append(("s_today_comp", "user", ref_ts, 1))
            c.executemany("INSERT INTO messages VALUES (?,?,?,?)", mrows)
            c.commit()
            stored_type = c.execute("SELECT typeof(timestamp) FROM messages WHERE session_id = 's_today_txt'").fetchone()[0]
            c.close()
            expect(stored_type == "text", f"R8 #4: s_today_txt stored as SQLite text (got {stored_type!r})")

            conn_big = hu.connect(db_big)
            acc_big = hu.Accumulator()
            t_big = time.monotonic()
            hu.scan_store(conn_big, acc_big, today=ref_day, now_epoch=ref_ts)
            big_elapsed = time.monotonic() - t_big
            conn_big.close()
            expect(
                acc_big.has_messages_section is True
                and acc_big.truncated is False
                and acc_big.today_sessions == 4
                and acc_big.today_prompts == 3
                and acc_big.total_prompts == 400003,
                f"R7 #2 + R8 #4: 800k indexed messages completed in {big_elapsed:.3f}s within 5M op budget "
                f"(has_msg={acc_big.has_messages_section}, trunc={acc_big.truncated}, s={acc_big.today_sessions}, p={acc_big.today_prompts}, tot={acc_big.total_prompts})",
            )

        print("R8 #1: unindexed 250k historical messages stay within 5M VM-op budget via the lean UDF scan")
        with tempfile.TemporaryDirectory() as td:
            db_unidx = Path(td) / "state.db"
            c = sqlite3.connect(db_unidx)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("INSERT INTO sessions VALUES ('s_old', ?)", (1700000000.0,))
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            base_old = 1700000000.0
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", base_old + i) for i in range(250000)]
            mrows.append(("s_today", "user", ref_ts))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            conn_u = hu.connect(db_unidx)
            acc_u = hu.Accumulator()
            hu.scan_store(conn_u, acc_u, today=ref_day, now_epoch=ref_ts)
            conn_u.close()
            expect(
                acc_u.has_messages_section is True
                and acc_u.truncated is False
                and acc_u.today_sessions == 1
                and acc_u.today_prompts == 1
                and acc_u.total_prompts == 125001,
                f"R8 #1: 250k unindexed messages succeeded within 5M op budget "
                f"(has_msg={acc_u.has_messages_section}, trunc={acc_u.truncated}, s={acc_u.today_sessions}, p={acc_u.today_prompts}, tot={acc_u.total_prompts})",
            )

        print("R8 #2: separate role and timestamp indexes force INDEXED BY timestamp on daily prompts while keeping role index for all-time")
        with tempfile.TemporaryDirectory() as td:
            db_sep = Path(td) / "state.db"
            c = sqlite3.connect(db_sep)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.execute("CREATE INDEX idx_role_only ON messages(role)")
            c.execute("CREATE INDEX idx_ts_only ON messages(timestamp)")
            base_old = 1700000000.0
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", base_old + i) for i in range(800000)]
            mrows.append(("s_today", "user", ref_ts))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            conn_s = hu.connect(db_sep)
            acc_s = hu.Accumulator()
            hu.scan_store(conn_s, acc_s, today=ref_day, now_epoch=ref_ts)
            conn_s.close()
            expect(
                acc_s.has_messages_section is True
                and acc_s.truncated is False
                and acc_s.today_sessions == 1
                and acc_s.today_prompts == 1
                and acc_s.total_prompts == 400001,
                f"R8 #2: 800k messages with separate role & timestamp indexes succeeded within 5M op budget "
                f"(has_msg={acc_s.has_messages_section}, trunc={acc_s.truncated}, s={acc_s.today_sessions}, p={acc_s.today_prompts}, tot={acc_s.total_prompts})",
            )

        print("R8 #3: timestamp COLLATE NOCASE uses BINARY range indexes via COLLATE BINARY; incompatible role collation composite rejected")
        with tempfile.TemporaryDirectory() as td:
            db_coll = Path(td) / "state.db"
            c = sqlite3.connect(db_coll)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL COLLATE NOCASE)")
            c.execute("CREATE INDEX idx_ts_bin ON messages(timestamp COLLATE BINARY)")
            c.execute("CREATE INDEX idx_rt_bin ON messages(role, timestamp COLLATE BINARY)")
            base_old = 1700000000.0
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", base_old + i) for i in range(800000)]
            mrows.append(("s_today", "user", ref_ts))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            conn_c = hu.connect(db_coll)
            acc_c = hu.Accumulator()
            hu.scan_store(conn_c, acc_c, today=ref_day, now_epoch=ref_ts)
            conn_c.close()
            expect(
                acc_c.has_messages_section is True
                and acc_c.truncated is False
                and acc_c.today_sessions == 1
                and acc_c.today_prompts == 1
                and acc_c.total_prompts == 400001,
                f"R8 #3a: timestamp COLLATE NOCASE with BINARY indexes succeeded within 5M op budget "
                f"(has_msg={acc_c.has_messages_section}, trunc={acc_c.truncated}, s={acc_c.today_sessions}, p={acc_c.today_prompts}, tot={acc_c.total_prompts})",
            )

        with tempfile.TemporaryDirectory() as td:
            db_role_coll = Path(td) / "state.db"
            c = sqlite3.connect(db_role_coll)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT COLLATE NOCASE, timestamp REAL)")
            c.execute("CREATE INDEX idx_rt_incompat ON messages(role COLLATE BINARY, timestamp COLLATE BINARY)")
            c.execute("CREATE INDEX idx_ts_compat ON messages(timestamp COLLATE BINARY)")
            c.execute("INSERT INTO messages VALUES ('s_upper', 'USER', ?)", (ref_ts,))
            c.commit()
            c.close()
            conn_rc = hu.connect(db_role_coll)
            single_i, prompt_i = hu._select_window_indexes(conn_rc, "messages", "timestamp", include_role_composite=True)
            acc_rc = hu.Accumulator()
            hu.scan_store(conn_rc, acc_rc, today=ref_day, now_epoch=ref_ts)
            conn_rc.close()
            expect(
                single_i == "idx_ts_compat" and prompt_i == "idx_ts_compat",
                f"R8 #3b: incompatible role COLLATE BINARY composite rejected in favor of standalone timestamp index ({single_i}, {prompt_i})",
            )
            expect(
                acc_rc.today_prompts == 1 and acc_rc.total_prompts == 1 and acc_rc.truncated is False,
                f"R8 #3b: role COLLATE NOCASE equality semantics preserved for 'USER' (today={acc_rc.today_prompts}, tot={acc_rc.total_prompts}, trunc={acc_rc.truncated})",
            )

        print("R9 #1: WITHOUT ROWID PRIMARY KEY range accepted via USING PRIMARY KEY on 800k messages")
        with tempfile.TemporaryDirectory() as td:
            db_wr = Path(td) / "state.db"
            c = sqlite3.connect(db_wr)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL PRIMARY KEY) WITHOUT ROWID")
            c.execute("CREATE INDEX idx_wr_role ON messages(role)")
            base_old = 1700000000.0
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", base_old + i) for i in range(800000)]
            mrows.append(("s_today", "user", ref_ts))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            conn_wr = hu.connect(db_wr)
            wr_single, wr_prompt = hu._select_window_indexes(conn_wr, "messages", "timestamp", include_role_composite=True)
            acc_wr = hu.Accumulator()
            hu.scan_store(conn_wr, acc_wr, today=ref_day, now_epoch=ref_ts)
            conn_wr.close()
            expect(
                wr_single is not None and wr_prompt is not None,
                f"R9 #1: WITHOUT ROWID primary key verified as usable range index ({wr_single}, {wr_prompt})",
            )
            expect(
                acc_wr.has_messages_section is True
                and acc_wr.truncated is False
                and acc_wr.today_sessions == 1
                and acc_wr.today_prompts == 1
                and acc_wr.total_prompts == 400001,
                f"R9 #1: 800k WITHOUT ROWID messages completed within 5M op budget "
                f"(has_msg={acc_wr.has_messages_section}, trunc={acc_wr.truncated}, s={acc_wr.today_sessions}, p={acc_wr.today_prompts}, tot={acc_wr.total_prompts})",
            )

        print("R9 #2: TEXT-affinity indexed timestamp is read through lexicographic index ranges within 5M op budget")
        with tempfile.TemporaryDirectory() as td:
            db_txt = Path(td) / "state.db"
            c = sqlite3.connect(db_txt)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp TEXT)")
            c.execute("CREATE INDEX idx_txt_role ON messages(role)")
            c.execute("CREATE INDEX idx_txt_ts ON messages(timestamp)")
            base_old = 1700000000.0
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", str(base_old + i)) for i in range(350000)]
            mrows.append(("s_today", "user", str(ref_ts)))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            conn_txt = hu.connect(db_txt)
            txt_single, txt_prompt = hu._select_window_indexes(conn_txt, "messages", "timestamp", include_role_composite=True)
            acc_txt = hu.Accumulator()
            hu.scan_store(conn_txt, acc_txt, today=ref_day, now_epoch=ref_ts)
            conn_txt.close()
            expect(
                txt_single is None and txt_prompt is None,
                f"R9 #2: TEXT-affinity timestamp skips forced range index selection ({txt_single}, {txt_prompt})",
            )
            expect(
                acc_txt.has_messages_section is True
                and acc_txt.truncated is False
                and acc_txt.today_sessions == 1
                and acc_txt.today_prompts == 1
                and acc_txt.total_prompts == 175001,
                f"R9 #2: 350k indexed TEXT messages completed within 5M op budget "
                f"(has_msg={acc_txt.has_messages_section}, trunc={acc_txt.truncated}, s={acc_txt.today_sessions}, p={acc_txt.today_prompts}, tot={acc_txt.total_prompts})",
            )

        print("R10 #1: sparse TEXT-affinity timestamp (800k NULLs + 1 today) skips NULLs via lexicographic index ranges within 5M op budget")
        with tempfile.TemporaryDirectory() as td:
            db_nulls = Path(td) / "state.db"
            c = sqlite3.connect(db_nulls)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp TEXT)")
            c.execute("CREATE INDEX idx_null_role ON messages(role)")
            c.execute("CREATE INDEX idx_null_ts ON messages(timestamp)")
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", None) for i in range(800000)]
            mrows.append(("s_today", "user", str(ref_ts)))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_nulls = hu.build_record(now=ref_utc)
            expect(
                rec_nulls is not None
                and rec_nulls.get("todaySessions") == 1
                and rec_nulls.get("todayPrompts") == 1
                and rec_nulls.get("totalPrompts") == 400001
                and rec_nulls["details"]["truncated"] is False,
                f"R10 #1: 800k NULL TEXT messages succeeded via build_record() "
                f"(s={rec_nulls.get('todaySessions') if rec_nulls else None}, p={rec_nulls.get('todayPrompts') if rec_nulls else None}, tot={rec_nulls.get('totalPrompts') if rec_nulls else None}, trunc={rec_nulls['details']['truncated'] if rec_nulls else None})",
            )

        print("R10 #2: text-heavy WITHOUT ROWID REAL PRIMARY KEY (350k underscore-text + 1 today numeric) stays within 5M op budget")
        with tempfile.TemporaryDirectory() as td:
            db_mix = Path(td) / "state.db"
            c = sqlite3.connect(db_mix)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL PRIMARY KEY) WITHOUT ROWID")
            c.execute("CREATE INDEX idx_mix_role ON messages(role)")
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", f"{160000000 + i}_0") for i in range(350000)]
            mrows.append(("s_today", "user", ref_ts))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_mix = hu.build_record(now=ref_utc)
            expect(
                rec_mix is not None
                and rec_mix.get("todaySessions") == 1
                and rec_mix.get("todayPrompts") == 1
                and rec_mix.get("totalPrompts") == 175001
                and rec_mix["details"]["truncated"] is False,
                f"R10 #2: 350k text-heavy WITHOUT ROWID REAL PK succeeded via build_record() "
                f"(s={rec_mix.get('todaySessions') if rec_mix else None}, p={rec_mix.get('todayPrompts') if rec_mix else None}, tot={rec_mix.get('totalPrompts') if rec_mix else None}, trunc={rec_mix['details']['truncated'] if rec_mix else None})",
            )

        print("R11 #1: dense TEXT-affinity histories (590k indexed + 540k role-only) stay within 5M VM-op budget")
        with tempfile.TemporaryDirectory() as td:
            db_dense_idx = Path(td) / "state.db"
            c = sqlite3.connect(db_dense_idx)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp TEXT)")
            c.execute("CREATE INDEX idx_d_role ON messages(role)")
            c.execute("CREATE INDEX idx_d_ts ON messages(timestamp)")
            base_old = 1700000000.0
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", str(base_old + i)) for i in range(590000)]
            mrows.append(("s_today", "user", str(ref_ts)))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_di = hu.build_record(now=ref_utc)
            expect(
                rec_di is not None
                and rec_di.get("todaySessions") == 1
                and rec_di.get("todayPrompts") == 1
                and rec_di.get("totalPrompts") == 295001
                and rec_di["details"]["truncated"] is False,
                f"R11 #1a: 590k indexed dense TEXT succeeded via lexicographic index ranges "
                f"(s={rec_di.get('todaySessions') if rec_di else None}, p={rec_di.get('todayPrompts') if rec_di else None}, tot={rec_di.get('totalPrompts') if rec_di else None}, trunc={rec_di['details']['truncated'] if rec_di else None})",
            )

        with tempfile.TemporaryDirectory() as td:
            db_dense_un = Path(td) / "state.db"
            c = sqlite3.connect(db_dense_un)
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp TEXT)")
            c.execute("CREATE INDEX idx_du_role ON messages(role)")
            base_old = 1700000000.0
            mrows = [("s_old", "user" if i % 2 == 0 else "assistant", str(base_old + i)) for i in range(540000)]
            mrows.append(("s_today", "user", str(ref_ts)))
            c.executemany("INSERT INTO messages VALUES (?,?,?)", mrows)
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_du = hu.build_record(now=ref_utc)
            expect(
                rec_du is not None
                and rec_du.get("todaySessions") == 1
                and rec_du.get("todayPrompts") == 1
                and rec_du.get("totalPrompts") == 270001
                and rec_du["details"]["truncated"] is False,
                f"R11 #1b: 540k role-only dense TEXT succeeded via the lean scan (no timestamp index) "
                f"(s={rec_du.get('todaySessions') if rec_du else None}, p={rec_du.get('todayPrompts') if rec_du else None}, tot={rec_du.get('totalPrompts') if rec_du else None}, trunc={rec_du['details']['truncated'] if rec_du else None})",
            )

        print("R12/R13/R14: sessions and prompts share one in-window scan; indexed TEXT timestamps are read through lexicographic index ranges")
        day_start = hu.day_start_epoch(ref_day)
        day_end = hu.day_start_epoch(ref_day + dt.timedelta(days=1))  # the collector's own calendar bounds
        # Anchor R12-R16 end-of-day so full-day text_today() spans stay <= anchor_now in every host timezone.
        r12_now_utc = dt.datetime.fromtimestamp(day_end - 1.0, tz=dt.timezone.utc)
        r12_now_ts = r12_now_utc.timestamp()
        txt_ddl = "CREATE TABLE messages (session_id TEXT, role TEXT, timestamp TEXT)"
        comp_ddl = (
            "CREATE TABLE messages (a INTEGER, b TEXT, session_id TEXT, role TEXT, timestamp TEXT,"
            " PRIMARY KEY (a, b)) WITHOUT ROWID"
        )

        def comp_rows(rows: list[tuple]) -> list[tuple]:
            return [(i, "k") + r for i, r in enumerate(rows)]

        txt_idx = ["CREATE INDEX idx_r12_role ON messages(role)", "CREATE INDEX idx_r12_ts ON messages(timestamp)"]
        sparse_one = [("s_today", "user", str(ref_ts))]
        r12_sessions = [("s_old", str(1700000000.0)), ("s_only", str(ref_ts))] + [
            (f"s_t{i}", str(ref_ts)) for i in range(31)
        ]
        sci_old = [("s_old", "user" if i % 2 == 0 else "assistant", f"{1700000000 + i:.9e}") for i in range(2000)]
        sci_today = [
            ("s_today", "user", f"{ref_ts:.9e}"),
            ("s_today", "user", f"{ref_ts:.12e}"),
            ("s_today", "user", f"{ref_ts * 1000:.12e}"),
            ("s_today", "user", f"{int(ref_ts)}.5e0"),
            ("s_today", "user", str(int(ref_ts)).translate(str.maketrans("0123456789", OTHER_SCRIPT_DIGITS[2]))),
        ]
        t0 = int(day_start)
        arabic = str.maketrans("0123456789", OTHER_SCRIPT_DIGITS[0])
        today_digits = str(int(ref_ts))
        utf16_rows = [
            ("s_today", "user", str(t0).translate(arabic)),
            ("s_today", "user", today_digits[:-2] + today_digits[-2:].translate(arabic)),
            ("s_old", "assistant", str(1700000000)),
        ]
        # (label, ddl, indexes, rows, with sessions table, want (sessions, prompts, total), want shape,
        #  optional insert sql, optional flag that few rows sit inside today's ranges, optional encoding)
        cases = [
            ("R12 #1a (timestamp, session_id) index, 500k old + 75k today", txt_ddl,
             ["CREATE INDEX idx_r12_role ON messages(role)",
              "CREATE INDEX idx_r12_ts_sid ON messages(timestamp, session_id)"],
             text_history(500000) + text_today(75000, day_start, day_end), True, (32, 37500, 287500), "ranged"),
            ("R12 #1b timestamp-only index, 325k old + 155k today, no NULLs", txt_ddl, txt_idx,
             text_history(325000) + text_today(155000, day_start, day_end), True, (32, 77500, 240000), "ranged"),
            ("R12 #1b messages-only (no sessions table)", txt_ddl, txt_idx,
             text_history(325000) + text_today(155000, day_start, day_end), False, (31, 77500, 240000), "ranged"),
            ("R12 #1c timestamp-only index, 325k old + 155k today + 50k NULLs", txt_ddl, txt_idx,
             text_history(325000) + text_today(155000, day_start, day_end) + text_nulls(50000), True,
             (32, 77500, 265000), "ranged"),
            ("R12 #2a WITHOUT ROWID INTEGER PRIMARY KEY, 800k NULLs + 1 today",
             "CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, timestamp TEXT) WITHOUT ROWID",
             txt_idx, [(i + 1, "s_null", "user" if i % 2 == 0 else "assistant", None) for i in range(800000)]
             + [(800001, "s_today", "user", str(ref_ts))], True, (33, 1, 400001), "ranged"),
            ("R12 #2b user column named rowid, 800k NULLs + 1 today",
             "CREATE TABLE messages (rowid TEXT, session_id TEXT, role TEXT, timestamp TEXT)", txt_idx,
             [("x",) + r for r in text_nulls(800000)] + [("x",) + sparse_one[0]], True, (33, 1, 400001), "ranged"),
            ("R12 #2c all three rowid aliases shadowed, 800k NULLs + 1 today",
             "CREATE TABLE messages (rowid TEXT, _rowid_ TEXT, oid TEXT, session_id TEXT, role TEXT, timestamp TEXT)",
             txt_idx, [("x", "y", "z") + r for r in text_nulls(800000)] + [("x", "y", "z") + sparse_one[0]],
             True, (33, 1, 400001), "ranged"),
            ("R12 #3 sparse scale-up, 1.2M NULLs + 1 today", txt_ddl, txt_idx,
             text_nulls(1200000) + sparse_one, True, (33, 1, 600001), "ranged"),
            ("R13 #1a prefix-deleted: 1.2M NULLs + 1 today at rowids 8,000,001..9,200,001", txt_ddl, txt_idx,
             [(8000001 + i,) + r for i, r in enumerate(text_nulls(1200000) + sparse_one)], True,
             (33, 1, 600001), "ranged",
             "INSERT INTO messages (rowid, session_id, role, timestamp) VALUES (?,?,?,?)"),
            ("R13 #1b WITHOUT ROWID composite PRIMARY KEY, 1.2M NULLs + 1 today", comp_ddl, txt_idx,
             comp_rows(text_nulls(1200000) + sparse_one), True, (33, 1, 600001), "ranged"),
            ("R13 #1c WITHOUT ROWID composite PRIMARY KEY, 800k dense rows", comp_ddl, txt_idx,
             comp_rows(text_history(800000)), True, (32, 0, 400000), "ranged"),
            ("R13 #1d composite PRIMARY KEY, 1.2M NULLs + 19,998 old + 1 today", comp_ddl, txt_idx,
             comp_rows(text_nulls(1200000) + text_history(19998) + sparse_one), True, (33, 1, 610000), "ranged"),
            ("R14 #1 composite PRIMARY KEY, 890k dense rows, no NULLs", comp_ddl, txt_idx,
             comp_rows(text_history(890000) + sparse_one), True, (33, 1, 445001), "ranged"),
            ("R14 #2 composite PRIMARY KEY, 1.2M NULLs + 19,999 old + 1 today (20,000 non-NULL)", comp_ddl, txt_idx,
             comp_rows(text_nulls(1200000) + text_history(19999) + sparse_one), True, (33, 1, 610001), "ranged"),
            ("R14 #3 sparse rowids: NULLs at 1..1.2M, 62 non-NULL at 2,000,001..63,000,001", txt_ddl, txt_idx,
             [(1 + i,) + r for i, r in enumerate(text_nulls(1200000))]
             + [(2000001 + 1000000 * k,) + r for k, r in enumerate(text_history(61) + sparse_one)], True,
             (33, 1, 600032), "ranged",
             "INSERT INTO messages (rowid, session_id, role, timestamp) VALUES (?,?,?,?)"),
            ("R14 #4 890k ISO-like text timestamps (not float()-parsable) + 1 epoch row today", txt_ddl, txt_idx,
             [("s_old", "user" if i % 2 == 0 else "assistant", f"2026-06-14 {i % 24:02d}:{i % 60:02d}:00")
              for i in range(890000)] + sparse_one, True, (33, 1, 445001), "ranged"),
            ("R14 #5 scientific-notation and full-width-digit text: 2,000 old + 5 today", txt_ddl, txt_idx,
             sci_old + sci_today, True, (33, 5, 1005), "ranged"),
            ("R15 #1 values one tick below midnight that float() rounds up to midnight", txt_ddl, txt_idx,
             [("s_today", "user", f"{t0 - 1}.9999999999"), ("s_today", "user", f"{t0 * 1000 - 1}.999999")],
             False, (1, 2, 2), "ranged"),
            ("R15 #2 UTF-16LE store: Arabic-Indic and mixed-script digits", txt_ddl, txt_idx, utf16_rows,
             False, (1, 2, 2), "lean", None, False, "UTF-16le"),
            ("R15 #2 UTF-16BE store: Arabic-Indic and mixed-script digits", txt_ddl, txt_idx, utf16_rows,
             False, (1, 2, 2), "lean", None, False, "UTF-16be"),
            ("R15 #3 composite PRIMARY KEY, 800k old scientific timestamps + 1 today", comp_ddl, txt_idx,
             comp_rows([("s_old", "user" if i % 2 == 0 else "assistant", f"{1700000000 + i:.9e}")
                        for i in range(800000)] + sparse_one), True, (33, 1, 400001), "ranged"),
            ("R15 #6 800k old scientific timestamps with two significant digits ('1.7e+09') + 1 today", comp_ddl, txt_idx,
             comp_rows([("s_old", "user" if i % 2 == 0 else "assistant", f"{1700000000 + i:.1e}")
                        for i in range(800000)] + sparse_one), True, (33, 1, 400001), "ranged"),
            ("R15 #7 800k future-dated timestamps (1800000000..) + 1 today", comp_ddl, txt_idx,
             comp_rows([("s_old", "user" if i % 2 == 0 else "assistant", str(1800000000 + i))
                        for i in range(800000)] + sparse_one), True, (33, 1, 400001), "ranged"),
            ("R16 #1 800k historical exponent timestamps '1e+09' + 1 today", comp_ddl, txt_idx,
             comp_rows([("s_old", "user" if i % 2 == 0 else "assistant", "1e+09") for i in range(800000)]
                       + sparse_one), True, (33, 1, 400001), "ranged"),
            ("R15 #4 mixed-script digits, Unicode whitespace and a numeric BLOB", txt_ddl, txt_idx,
             [("s_today", "user", today_digits[:-2] + today_digits[-2:].translate(arabic)),
              ("s_today", "user", today_digits[:5] + "." + today_digits[5:].translate(arabic) + "e5"),
              ("s_today", "user", chr(0xA0) + today_digits),
              ("s_today", "user", today_digits + chr(0x3000)),
              ("s_today", "user", sqlite3.Binary(today_digits.encode())),
              ("s_old", "assistant", str(1700000000))], False, (1, 5, 5), "ranged"),
        ]
        for case in cases:
            label, ddl, idxs, rows, with_sessions, want, want_shape = case[:7]
            insert = case[7] if len(case) > 7 else None
            few_in_range = case[8] if len(case) > 8 else (want_shape == "ranged" and want[1] <= 10)
            encoding = case[9] if len(case) > 9 else None
            with tempfile.TemporaryDirectory() as td:
                db_tc = seed_text_store(td, ddl, idxs, rows, r12_sessions if with_sessions else None, insert, encoding)
                os.environ["HERMES_HOME"] = td
                rec_tc = hu.build_record(now=r12_now_utc)
                got = (
                    None if rec_tc is None else (
                        rec_tc.get("todaySessions"), rec_tc.get("todayPrompts"), rec_tc.get("totalPrompts"),
                        rec_tc["details"]["truncated"],
                    )
                )
                expect(got == (*want, False), f"{label}: sessions/prompts/total/truncated {got} (want {(*want, False)})")
                conn_tc = hu.connect(db_tc)
                # Few rows fall inside today's ranges, so the in-window query must answer without
                # scanning the table: a table scan is aborted by the per-statement VM-op cap.
                shape, scan, n_clauses, _ = window_scan(
                    conn_tc, "messages", r12_now_ts, day_start, day_end, NO_SCAN_CAP if few_in_range else None
                )
                conn_tc.close()
                expect(shape == want_shape, f"{label}: {shape} scan built from {n_clauses} clauses (want {want_shape})")
                if few_in_range:
                    expect(scan is not None and scan["p"] == want[1],
                           f"{label}: in-window query answered {dict(scan) if scan else None} under a "
                           f"{NO_SCAN_CAP:,} VM-op cap per statement")

        # Range-level checks use fixed epoch bounds, so they hold in any host timezone:
        #   fine window:    2026-06-15 in UTC-7                          [1781506800, 1781593200)
        #   coarse window:  2027-01-15 in UTC-8, a day that starts just below 1.8e9   [1799996400, 1800082800)
        #   widest window:  the whole-minute start with the most ranges between 1e9 and 2e9
        print("R14 #6 + R15 #5 + R16 #2: the text ranges are pairwise disjoint, select every float()-parsable spelling of an in-window timestamp exactly once, skip historical and future values, and are used only in UTF-8 databases")
        conn_f = sqlite3.connect(":memory:", isolation_level=None)
        conn_f.row_factory = sqlite3.Row
        conn_f.execute("CREATE TABLE messages (timestamp TEXT)")
        conn_f.execute("CREATE INDEX idx_ts ON messages(timestamp)")

        def ranges_of(lo: float, hi: float):
            branches = hu._text_window_branches("timestamp", lo, hi)
            sql = " UNION ALL ".join(f"SELECT rowid FROM messages INDEXED BY idx_ts WHERE {cond}" for cond, _ in branches)
            return sql, [p for _, ps in branches for p in ps], branches

        def hits_of(sql: str, params: list, form) -> int:
            conn_f.execute("DELETE FROM messages")
            conn_f.execute("INSERT INTO messages VALUES (?)", (form,))
            return int(conn_f.execute(f"SELECT COUNT(*) FROM ({sql})", params).fetchone()[0])

        fine = (1781506800.0, 1781593200.0)
        coarse = (1799996400.0, 1800082800.0)
        widest = (1234563540.0, 1234563540.0 + 86400.0)
        for name, (lo, hi) in (("fine", fine), ("coarse", coarse), ("widest", widest)):
            sql, params, branches = ranges_of(lo, hi)
            # pairwise disjoint: Python compares these bounds in code point order, UTF-8 in byte order
            low_key = "timestamp COLLATE BINARY"
            spans = sorted(
                (("", ps[0]) if cond.startswith(f"{low_key} < ?") else (ps[0], None) if cond.endswith(">= ?") else (ps[0], ps[1]))
                for cond, ps in branches
            )
            overlap = [(a1, b1, a2) for (a1, b1), (a2, _) in zip(spans, spans[1:]) if a2 < (b1 or "\U0010ffff")]
            empty = [(a, b) for a, b in spans if b is not None and a >= b]
            expect(not overlap and not empty,
                   f"R16 #2 ({name} window): {len(branches)} ranges are pairwise disjoint and non-empty "
                   f"(overlapping: {overlap[:3]}, empty: {empty[:3]})")
            expect(2 * len(params) + 24 <= 2000,
                   f"R16 ({name} window): a sessions+messages query binds {2 * len(params) + 24} parameters, under this "
                   f"SQLite build's limit of 2,000 ({len(branches)} ranges per table)")

        for name, (lo, hi) in (("fine", fine), ("coarse", coarse)):
            sql, params, branches = ranges_of(lo, hi)
            first = int(lo)
            picked = random.Random(20260615)
            moments = [first, first + 1, first + 43200, int(hi) - 1]
            if name == "fine":
                moments += [first + picked.randrange(86400) for _ in range(10)]
            fuzz = random.Random(181506800)
            candidates = [form for moment in moments for form in text_forms(float(moment))]
            candidates += [
                random_text_form(fuzz, (lo + fuzz.random() * 86399.9) * fuzz.choice((1, 1, 1000, 10 ** fuzz.randint(-6, 6))))
                for _ in range(12000 if name == "fine" else 4000)
            ]
            # R15 #1: a value one tick below midnight that float() rounds up to midnight, in seconds and millis
            candidates += [f"{first - 1}.9999999999", f"{first * 1000 - 1}.999999", f"{first - 1}.99999999999e0"]
            # a digit in another script after ASCII digits, at every position; Unicode whitespace
            candidates += mixed_script_forms(float(first)) + mixed_script_forms(float(first) + 43200.0)
            candidates += [chr(0xA0) + str(first), str(first) + chr(0x3000), chr(0x2028) + str(first)]
            forms_ok = forms_bad = 0
            bad: list[tuple[str, int]] = []
            for form in candidates:
                ts = hu.clean_epoch(form, hi)
                if ts is None or not (lo <= ts < hi):
                    continue  # outside this window: hu_in_day() rejects it, so the ranges need not hold it
                hits = hits_of(sql, params, form)
                if hits == 1:
                    forms_ok += 1
                else:
                    forms_bad += 1
                    bad.append((form, hits))
            want_ok = 8000 if name == "fine" else 3000
            expect(forms_ok > want_ok and forms_bad == 0,
                   f"R14 #6 ({name} window): {forms_ok} in-window text forms (structured and random) selected exactly once, "
                   f"{forms_bad} not (want > {want_ok:,} and 0; e.g. {bad[:4]})")

        # R16 #1 and #2: what sorts past the window's bounds is visited only when it can be in-window
        fine_mid, coarse_lo = 1781506800, 1799996400
        must_visit = {
            "fine": ["1781593e3", "1781593E3", "178159e4", "1.78159e9", "1.781593e9", "17.8159e8", "1781593_199",
                     "178159_3199", "1_781506800", "1.7815_9e9", "1781506799.9999999999", "1781506799999.999999",
                     "1781506800", "1781593199", "1.781506800e9"],
            "coarse": ["1.8e9", "1.80e9", "1.800e9", "18e8", "1.800082e9", "1.8000827e9", "1799996400", "1799999999",
                       "1800000000", "1800082799", "1800082799.999", "1799996399.9999999999", "1799996399999.999999",
                       "1.7999964e9", "17.999964e8", "179.99964e7", "1.79999640e9", "17.9999999e8", "180e7"],
        }
        never_visit = {
            "fine": [str(fine_mid - 3), str(fine_mid * 1000 - 3000), "1700000000", "1700000000000", f"{1700000000:.9e}",
                     "17.4e8", "1.7e9", "1.78e9", "1.781e9", "1e+09", "17e8", "178e7", "1781e6", "17815e5",
                     "1800000000", "1900000000", "1.8e9", "1.9e+09", str(1781593200), "1.7815932e9", "1.7816e9",
                     "178159320e1", "17815932e2", "1781594e3", "17816e5", "1782e6", "179e7", "18e8", "2e9", "1.79e9",
                     "1.782e9", "2026-06-14 12:00:00"],
            "coarse": ["1.9e+09", "1.7e9", "1.79e9", "1.799e9", "1.7999e9", "1.79999e9", "1.799996e9", "1.7999963e9",
                       "17.9e8", "17.99e8", "179e7", "17e8", "1e+09", "1800082800", "1.8000828e9", "1.80008280e9",
                       "18000828e2", "1800083e3", "18001e5", "1801e6", "181e7", "19e8", "2e9", "1.81e9"],
        }
        for name, (lo, hi) in (("fine", fine), ("coarse", coarse)):

            def in_this_window(value: str) -> bool:
                ts = hu.clean_epoch(value, hi)
                return ts is not None and lo <= ts < hi

            # Both lists are checked against clean_epoch() first, so a typo cannot turn a coverage
            # check into a demand that an out-of-window value be selected (R17 #5).
            not_in = [v for v in must_visit[name] if not in_this_window(v)]
            still_in = [v for v in never_visit[name] if in_this_window(v)]
            expect(not not_in and not still_in,
                   f"R17 #5 ({name} window): must-visit values are in the window and never-visit values are outside it "
                   f"(not in: {not_in}, still in: {still_in})")
            sql, params, branches = ranges_of(lo, hi)
            missed = [v for v in must_visit[name] if hits_of(sql, params, v) != 1]
            visited = [v for v in never_visit[name] if hits_of(sql, params, v)]
            expect(not missed, f"R16 ({name} window): every in-window abbreviated spelling is selected exactly once (not: {missed})")
            expect(not visited, f"R15 #5 ({name} window): no historical or future value is inside the ranges (visited: {visited})")
        wide = hu._text_window_branches("timestamp", 999999999.0, 1000063999.0)
        expect(len(wide) == 1 and wide[0][1] == ("",),
               f"R14 #6: a window crossing a digit width falls back to one range ({len(wide)})")
        conn_f.close()

        # R16 #2 as a store: the coarse-boundary day with 1.1M future and historical scientific rows
        with tempfile.TemporaryDirectory() as td:
            db_c = seed_text_store(
                td, txt_ddl, txt_idx,
                [("s_future", "user" if i % 2 == 0 else "assistant", "1.9e+09") for i in range(800000)]
                + [("s_old", "user" if i % 2 == 0 else "assistant", "1.7e+09") for i in range(300000)]
                + [("s_today", "user", "1.8e9"), ("s_today", "user", str(coarse_lo + 3600)),
                   ("s_today", "assistant", "1.800082e9")],
            )
            conn_c = hu.connect(db_c)
            shape_c, scan_c, n_cl, _ = window_scan(conn_c, "messages", coarse[1], coarse[0], coarse[1], NO_SCAN_CAP)
            conn_c.close()
            expect(shape_c == "ranged" and scan_c is not None and (scan_c["n"], scan_c["p"]) == (3, 2),
                   f"R16 #2: coarse-boundary day, 1.1M future and historical scientific rows: in-window query answered "
                   f"{dict(scan_c) if scan_c else None} under a {NO_SCAN_CAP:,} VM-op cap (want 3 rows, 2 prompts)")

        # R15 #2: BINARY collation orders stored bytes, and the ranges reason about UTF-8 bytes only
        gated = {}
        for enc in ("UTF-8", "UTF-16le", "UTF-16be"):
            conn_e = sqlite3.connect(":memory:", isolation_level=None)
            conn_e.row_factory = sqlite3.Row
            conn_e.execute(f"PRAGMA encoding = '{enc}'")
            conn_e.execute("CREATE TABLE messages (timestamp TEXT)")
            conn_e.execute("CREATE INDEX idx_ts ON messages(timestamp)")
            gated[enc] = hu._select_text_index(conn_e, "messages", "timestamp")
            conn_e.close()
        expect(gated == {"UTF-8": "idx_ts", "UTF-16le": None, "UTF-16be": None},
               f"R15 #5: the ranges are enabled for UTF-8 databases only (selected index by encoding: {gated})")

        print("Tier 1 #4: >730 active session days retains the newest 730 days and still flags truncation")
        with tempfile.TemporaryDirectory() as td:
            db_days = Path(td) / "state.db"
            c = sqlite3.connect(db_days)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.executemany(
                "INSERT INTO sessions VALUES (?, ?)",
                [
                    (f"s-{i}", hu.day_start_epoch(ref_day - dt.timedelta(days=i)) + 43200.0)
                    for i in range(800)
                ],
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            conn_d = hu.connect(db_days)
            acc_d = hu.Accumulator()
            hu.scan_store(conn_d, acc_d, today=ref_day, now_epoch=r12_now_ts)
            conn_d.close()
            want_oldest = ref_day - dt.timedelta(days=729)
            expect(
                len(acc_d.session_days) == 730
                and min(acc_d.session_days) == want_oldest
                and max(acc_d.session_days) == ref_day
                and acc_d.truncated is True,
                f"Tier 1 #4a: scan_store kept newest 730 days [{min(acc_d.session_days)}..{max(acc_d.session_days)}] "
                f"(want [{want_oldest}..{ref_day}]), truncated={acc_d.truncated}",
            )
            rec_d = hu.build_record(now=r12_now_utc)
            want_tail_first = hu.day_string(ref_day - dt.timedelta(days=hu.MAX_ACTIVE_DATES - 1))
            expect(
                rec_d is not None
                and rec_d.get("activeDays") == 730
                and len(rec_d.get("activeDates") or []) == hu.MAX_ACTIVE_DATES
                and rec_d["activeDates"][0] == want_tail_first
                and rec_d["activeDates"][-1] == hu.day_string(ref_day)
                and rec_d["details"]["truncated"] is True
                and "session_days_capped" in rec_d["details"]["warnings"],
                f"Tier 1 #4b: build_record activeDays={rec_d.get('activeDays') if rec_d else None}, "
                f"tail=[{rec_d['activeDates'][0] if rec_d else None}..{rec_d['activeDates'][-1] if rec_d else None}], "
                f"truncated={rec_d['details']['truncated'] if rec_d else None}",
            )

        with tempfile.TemporaryDirectory() as td:
            db_days_inv = Path(td) / "state.db"
            c = sqlite3.connect(db_days_inv)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.executemany(
                "INSERT INTO sessions VALUES (?, ?)",
                [
                    (f"s-{i}", hu.day_start_epoch(ref_day - dt.timedelta(days=i)) + 43200.0)
                    for i in range(730)
                ]
                + [("s-bad", 1e15)],
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_inv = hu.build_record(now=r12_now_utc)
            expect(
                rec_inv is not None
                and rec_inv.get("activeDays") == 730
                and rec_inv["details"]["truncated"] is True,
                f"Tier 1 #4c: 730 valid days + 1 invalid timestamp preserves all 730 days and flags truncated "
                f"(activeDays={rec_inv.get('activeDays') if rec_inv else None}, "
                f"truncated={rec_inv['details']['truncated'] if rec_inv else None})",
            )

        print("Tier 1 Blind Spot #2: late bound_aggregate() saturation syncs details.truncated and details.saturated")
        with tempfile.TemporaryDirectory() as td:
            db_sat = Path(td) / "state.db"
            c = sqlite3.connect(db_sat)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            ref_yest_ts = hu.day_start_epoch(ref_day - dt.timedelta(days=1)) + 43200.0
            c.executemany(
                "INSERT INTO sessions VALUES (?, ?)",
                [("s1", ref_ts), ("s2", ref_ts), ("s3", ref_ts), ("s4", ref_yest_ts), ("s5", ref_yest_ts)],
            )
            c.executemany(
                "INSERT INTO messages VALUES (?, 'user', ?)",
                [("s1", ref_ts), ("s2", ref_ts), ("s3", ref_ts), ("s4", ref_yest_ts), ("s5", ref_yest_ts)],
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            orig_max_agg = hu.MAX_AGGREGATE_VALUE
            try:
                hu.MAX_AGGREGATE_VALUE = 4
                rec_sat = hu.build_record(now=ref_utc)
                expect(
                    rec_sat is not None
                    and rec_sat.get("totalPrompts") is None
                    and rec_sat.get("totalSessions") is None
                    and rec_sat.get("todayPrompts") == 3
                    and rec_sat.get("todaySessions") == 3
                    and rec_sat.get("activeDays") == 2
                    and rec_sat["details"]["truncated"] is True
                    and rec_sat["details"]["saturated"] is True,
                    f"Tier 1 BS#2a: late totalPrompts/totalSessions saturation sets truncated+saturated "
                    f"(totP={rec_sat.get('totalPrompts') if rec_sat else None}, "
                    f"totS={rec_sat.get('totalSessions') if rec_sat else None}, "
                    f"trunc={rec_sat['details']['truncated'] if rec_sat else None}, "
                    f"sat={rec_sat['details']['saturated'] if rec_sat else None})",
                )
            finally:
                hu.MAX_AGGREGATE_VALUE = orig_max_agg

        with tempfile.TemporaryDirectory() as td:
            db_sat_ad = Path(td) / "state.db"
            c = sqlite3.connect(db_sat_ad)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            ref_yest_ts = hu.day_start_epoch(ref_day - dt.timedelta(days=1)) + 43200.0
            c.execute("INSERT INTO sessions VALUES ('s1', ?)", (ref_yest_ts,))
            c.execute("INSERT INTO messages VALUES ('s1', 'user', ?)", (ref_ts,))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            orig_max_agg = hu.MAX_AGGREGATE_VALUE
            try:
                hu.MAX_AGGREGATE_VALUE = 1
                rec_sat_ad = hu.build_record(now=ref_utc)
                expect(
                    rec_sat_ad is not None
                    and rec_sat_ad.get("totalSessions") == 1
                    and rec_sat_ad.get("todaySessions") == 1
                    and rec_sat_ad.get("totalPrompts") == 1
                    and rec_sat_ad.get("todayPrompts") == 1
                    and rec_sat_ad.get("activeDays") is None
                    and rec_sat_ad["details"]["truncated"] is True
                    and rec_sat_ad["details"]["saturated"] is True
                    and "counter_saturated" in rec_sat_ad["details"]["warnings"],
                    f"Tier 1 BS#2b: late activeDays-only saturation sets truncated+saturated "
                    f"(activeDays={rec_sat_ad.get('activeDays') if rec_sat_ad else None}, "
                    f"trunc={rec_sat_ad['details']['truncated'] if rec_sat_ad else None}, "
                    f"sat={rec_sat_ad['details']['saturated'] if rec_sat_ad else None})",
                )
            finally:
                hu.MAX_AGGREGATE_VALUE = orig_max_agg

        # ------------------------------------------------------------------
        # Tier 2 Regression Tests
        # ------------------------------------------------------------------
        full_usage_ddl = (
            "CREATE TABLE session_model_usage ("
            "session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,"
            "input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,"
            "cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,"
            "actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,"
            "api_call_count INTEGER, task TEXT)"
        )

        print("Tier 2 #1: messages budget starvation preserves tokens, mid-cursor sqlite error stages atomically")
        # 1a: huge messages table exhausts budget AFTER session_model_usage already succeeded.
        with tempfile.TemporaryDirectory() as td:
            db_starve = Path(td) / "state.db"
            c = sqlite3.connect(db_starve)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c.execute("INSERT INTO sessions VALUES ('s1', ?)", (ref_ts,))
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.executemany(
                "INSERT INTO messages VALUES ('s1', 'user', ?)",
                [(ref_ts - 86400 - i,) for i in range(6000)],
            )
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',800,200,0,0,0,0.05,NULL,'estimated',?,?,2,'coding')",
                (ref_ts, ref_ts),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            orig_budget = hu.SQLITE_OP_BUDGET
            try:
                hu.SQLITE_OP_BUDGET = 20_000
                rec_st = hu.build_record(now=ref_utc)
            finally:
                hu.SQLITE_OP_BUDGET = orig_budget
            expect(
                rec_st is not None
                and rec_st["hasLocalStats"] is True
                and rec_st["hasPromptStats"] is False
                and rec_st.get("todayTotalTokens") == 1000
                and rec_st["details"]["totals"]["tokens"] == 1000
                and "todayPrompts" not in rec_st
                and rec_st["details"]["truncated"] is True
                and "sqlite_budget_exceeded" in rec_st["details"]["warnings"]
                and rec_st["details"]["stores"] == {"found": 1, "scanned": 1, "failed": 0},
                f"Tier 2 #1a: messages budget starvation kept 1000 tokens and emitted sqlite_budget_exceeded "
                f"(tok={rec_st.get('todayTotalTokens') if rec_st else None}, hasPrompt={rec_st.get('hasPromptStats') if rec_st else None}, "
                f"warns={rec_st['details']['warnings'] if rec_st else None}, stores={rec_st['details']['stores'] if rec_st else None})",
            )

        # 1b: multi-store atomic staging — Store 2 aborts mid-cursor on indexed session_model_usage;
        # Store 1 totals stay uncorrupted and Store 2 sessions/prompts are NOT leaked.
        with tempfile.TemporaryDirectory() as td:
            db1 = Path(td) / "state.db"
            c1 = sqlite3.connect(db1)
            c1.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c1.execute("INSERT INTO sessions VALUES ('s1', ?)", (ref_ts,))
            c1.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c1.execute("INSERT INTO messages VALUES ('s1', 'user', ?)", (ref_ts,))
            c1.execute(full_usage_ddl)
            c1.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',500,0,0,0,0,0.02,NULL,'estimated',?,?,1,'ordinary')",
                (ref_ts, ref_ts),
            )
            c1.commit()
            c1.close()

            p2 = Path(td) / "profiles" / "p2"
            p2.mkdir(parents=True)
            db2 = p2 / "state.db"
            c2 = sqlite3.connect(db2)
            c2.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c2.executemany("INSERT INTO sessions VALUES (?, ?)", [(f"s2_{i}", ref_ts) for i in range(10)])
            c2.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c2.executemany("INSERT INTO messages VALUES (?, 'user', ?)", [(f"s2_{i}", ref_ts) for i in range(10)])
            c2.execute(full_usage_ddl)
            c2.execute("CREATE INDEX idx_u_last ON session_model_usage(last_seen)")
            c2.executemany(
                "INSERT INTO session_model_usage VALUES (?,'m2','nous','',100,0,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
                [(f"s2_{i}", ref_ts - i, ref_ts - i) for i in range(5000)],
            )
            c2.commit()
            c2.close()

            os.environ["HERMES_HOME"] = td
            orig_budget = hu.SQLITE_OP_BUDGET
            try:
                hu.SQLITE_OP_BUDGET = 20_000
                rec_ms = hu.build_record(now=ref_utc)
            finally:
                hu.SQLITE_OP_BUDGET = orig_budget
            expect(
                rec_ms is not None
                and rec_ms["hasLocalStats"] is True
                and rec_ms.get("totalSessions") == 1
                and rec_ms.get("totalPrompts") == 1
                and rec_ms["details"]["totals"]["tokens"] == 500
                and rec_ms["details"]["truncated"] is True
                and "sqlite_budget_exceeded" in rec_ms["details"]["warnings"]
                and rec_ms["details"]["stores"] == {"found": 2, "scanned": 1, "failed": 1},
                f"Tier 2 #1b: aborted Store 2 never leaked sessions/prompts into Store 1 totals "
                f"(sess={rec_ms.get('totalSessions') if rec_ms else None}, prompts={rec_ms.get('totalPrompts') if rec_ms else None}, "
                f"tok={rec_ms['details']['totals'].get('tokens') if rec_ms else None}, "
                f"stores={rec_ms['details']['stores'] if rec_ms else None}, warns={rec_ms['details']['warnings'] if rec_ms else None})",
            )

        # 1c: mid-cursor sqlite3.Error in message_day_weights is caught cleanly without raising.
        conn_mw = make_memory_conn()
        conn_mw.executemany(
            "INSERT INTO messages VALUES (?, 'assistant', ?)",
            [(f"s{i}", ref_ts - (i % 5) * 86400) for i in range(400)],
        )
        step_counter = {"n": 0}

        def _trip_mid_weights() -> int:
            step_counter["n"] += 1
            return 1 if step_counter["n"] >= 3 else 0

        conn_mw.set_progress_handler(_trip_mid_weights, 50)
        acc_mw = hu.Accumulator()
        w_err = hu.message_day_weights(conn_mw, [f"s{i}" for i in range(400)], acc_mw, now_epoch=ref_ts)
        conn_mw.set_progress_handler(None, 0)
        conn_mw.close()
        expect(
            isinstance(w_err, dict)
            and acc_mw.truncated is True
            and "sqlite_budget_exceeded" in acc_mw.warnings,
            f"Tier 2 #1c: message_day_weights caught mid-cursor interrupted cleanly (trunc={acc_mw.truncated}, warns={acc_mw.warnings})",
        )

        # 1d: unreadable corrupt DB file closes handle and reports store_unreadable + failed=1.
        with tempfile.TemporaryDirectory() as td:
            (Path(td) / "state.db").write_bytes(b"not a valid sqlite database file at all")
            os.environ["HERMES_HOME"] = td
            rec_bad = hu.build_record(now=ref_utc)
            expect(
                rec_bad is not None
                and rec_bad["hasLocalStats"] is False
                and rec_bad["details"]["truncated"] is True
                and "store_unreadable" in rec_bad["details"]["warnings"]
                and rec_bad["details"]["stores"] == {"found": 1, "scanned": 0, "failed": 1},
                f"Tier 2 #1d: corrupt state.db reported store_unreadable + stores.failed=1 "
                f"(stores={rec_bad['details']['stores'] if rec_bad else None}, warns={rec_bad['details']['warnings'] if rec_bad else None})",
            )

        print("Tier 2 #2: clamp_token rejects corrupt values as None and flags >2^53 saturation")
        for bad_val in (-500, float("nan"), float("inf"), float("-inf"), 12.5, "bad", "12.5", "", True, False, b"12"):
            acc_ct = hu.Accumulator()
            res = hu.clamp_token(bad_val, acc_ct)
            expect(
                res is None and acc_ct.truncated is True and acc_ct.saturated is False and "corrupt_counter" in acc_ct.warnings,
                f"Tier 2 #2a: clamp_token({bad_val!r}) -> None + corrupt_counter (got res={res}, sat={acc_ct.saturated}, w={acc_ct.warnings})",
            )
        acc_ok = hu.Accumulator()
        expect(
            hu.clamp_token(10.0, acc_ok) == 10
            and hu.clamp_token("42", acc_ok) == 42
            and hu.clamp_token(hu.MAX_TOKEN_VALUE, acc_ok) == hu.MAX_TOKEN_VALUE
            and acc_ok.truncated is False
            and acc_ok.saturated is False
            and not acc_ok.warnings,
            "Tier 2 #2b: clamp_token accepts valid exact int/float/string up to 2^53 cleanly",
        )
        acc_ov = hu.Accumulator()
        expect(
            hu.clamp_token(hu.MAX_TOKEN_VALUE + 1, acc_ov) is None
            and acc_ov.saturated is True
            and acc_ov.truncated is True
            and "counter_saturated" in acc_ov.warnings,
            f"Tier 2 #2c: clamp_token(2^53 + 1) -> None + saturated + counter_saturated (w={acc_ov.warnings})",
        )
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m_bad','nous','',-500,'bad',NULL,NULL,NULL,0.01,NULL,'estimated',?,?,-1,'ordinary')",
                (ref_ts, ref_ts),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_corrupt = hu.build_record(now=ref_utc)
            expect(
                rec_corrupt["details"]["totals"]["tokens"] is None
                and "todayTotalTokens" not in rec_corrupt
                and rec_corrupt["details"]["totals"]["unknownCallRows"] == 1
                and rec_corrupt["details"]["truncated"] is True
                and "corrupt_counter" in rec_corrupt["details"]["warnings"],
                f"Tier 2 #2d: corrupt token/call row stays None (not 0) with corrupt_counter ({rec_corrupt['details']})",
            )
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m_sat','nous','',?,10,0,0,?,0.01,NULL,'estimated',?,?,?,'ordinary')",
                (hu.MAX_TOKEN_VALUE + 1, hu.MAX_TOKEN_VALUE + 5, ref_ts, ref_ts, hu.MAX_TOKEN_VALUE + 1),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_ov = hu.build_record(now=ref_utc)
            expect(
                rec_ov["modelUsage"]["m_sat"]["inputTokens"] is None
                and rec_ov["modelUsage"]["m_sat"]["outputTokens"] == 10
                and rec_ov["details"]["totals"]["reasoning"] is None
                and rec_ov["details"]["totals"]["unknownCallRows"] == 1
                and rec_ov["details"]["saturated"] is True
                and rec_ov["details"]["truncated"] is True
                and "counter_saturated" in rec_ov["details"]["warnings"],
                f"Tier 2 #2e: single-row >2^53 counters reject as None + saturated + counter_saturated ({rec_ov['details']})",
            )

        print("Tier 2 #3: latestStatusRows null-cost bucketing, numeric-TEXT finite_cost, >1e12 cost saturation, providerUsage null+actualCostUsd")
        acc_fc = hu.Accumulator()
        expect(
            hu.finite_cost("0.125", acc_fc) == 0.125
            and hu.finite_cost(0, acc_fc) == 0.0
            and acc_fc.truncated is False,
            "Tier 2 #3a: finite_cost accepts numeric TEXT and zero without warnings",
        )
        for bad_cost in (True, False, -0.01, float("nan"), float("inf"), "not-a-cost"):
            acc_fc_bad = hu.Accumulator()
            expect(
                hu.finite_cost(bad_cost, acc_fc_bad) is None
                and acc_fc_bad.truncated is True
                and "corrupt_counter" in acc_fc_bad.warnings,
                f"Tier 2 #3b: finite_cost({bad_cost!r}) rejected with corrupt_counter",
            )
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute("INSERT INTO session_model_usage VALUES ('s1','m1','p_null_est','',100,50,0,0,0,NULL,NULL,'estimated',?,?,1,'ordinary')", (ref_ts, ref_ts))
            c.execute("INSERT INTO session_model_usage VALUES ('s2','m1','p_null_act','',100,50,0,0,0,NULL,NULL,'actual',?,?,1,'ordinary')", (ref_ts, ref_ts))
            c.execute("INSERT INTO session_model_usage VALUES ('s3','m1','p_actual_txt','',100,50,0,0,0,NULL,'0.125','actual',?,?,1,'ordinary')", (ref_ts, ref_ts))
            c.execute("INSERT INTO session_model_usage VALUES ('s4','m1','p_included','subscription_included',100,50,0,0,0,NULL,NULL,'included',?,?,1,'ordinary')", (ref_ts, ref_ts))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_cost = hu.build_record(now=ref_utc)
            lsr = rec_cost["details"]["totals"]["latestStatusRows"]
            pu = rec_cost["providerUsage"]
            expect(
                lsr == {"estimated": 0, "actual": 1, "included": 1, "unknown": 2},
                f"Tier 2 #3c: null-cost estimated/actual rows bucketed into unknown ({lsr})",
            )
            expect(
                pu["p_null_est"]["estimatedCostUsd"] is None
                and pu["p_null_est"]["actualCostUsd"] is None
                and pu["p_actual_txt"]["estimatedCostUsd"] is None
                and pu["p_actual_txt"]["actualCostUsd"] == 0.125
                and pu["p_included"]["estimatedCostUsd"] is None
                and pu["p_included"]["actualCostUsd"] is None,
                f"Tier 2 #3d: providerUsage emits null for unobserved cost and exposes actualCostUsd ({pu})",
            )
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute("INSERT INTO session_model_usage VALUES ('s1','m1','nous','',10,0,0,0,0,6e11,NULL,'estimated',?,?,1,'ordinary')", (ref_ts, ref_ts))
            c.execute("INSERT INTO session_model_usage VALUES ('s2','m1','nous','',10,0,0,0,0,6e11,NULL,'estimated',?,?,1,'ordinary')", (ref_ts, ref_ts))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_csat = hu.build_record(now=ref_utc)
            expect(
                rec_csat["details"]["totals"]["estimatedUsd"] == 1e12
                and rec_csat["details"]["saturated"] is True
                and rec_csat["details"]["truncated"] is True
                and "counter_saturated" in rec_csat["details"]["warnings"],
                f"Tier 2 #3e: cost sum > 1e12 flags saturated + truncated + counter_saturated ({rec_csat['details']})",
            )

        print("Tier 2 #4a: multi-day boundary_covered fix (use observed message weights; fallback only on 0 messages) and _compressed_summary filtering")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL, _compressed_summary INTEGER)")
            d1_noon = hu.day_start_epoch(ref_day - dt.timedelta(days=1)) + 43200.0
            d2_noon = hu.day_start_epoch(ref_day) + 43200.0
            d2_end_utc = dt.datetime.fromtimestamp(d2_noon + 3600.0, tz=dt.timezone.utc)
            # s1: Day 1 has 2 usable assistant messages inside [row_first_day, row_last_day], Day 2 has 0.
            # Previously, strict boundary_covered discarded all message timestamps and smeared 500/500;
            # now observed assistant messages in range are respected (1000 on Day 1, 0 on Day 2).
            c.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?, 0)", (d1_noon,))
            c.execute("INSERT INTO messages VALUES ('s1', 'assistant', ?, 0)", (d1_noon + 60.0,))
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',1000,0,0,0,0,0.01,NULL,'estimated',?,?,2,'ordinary')",
                (d1_noon, d2_noon),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_d2 = hu.build_record(now=d2_end_utc)
            yest_str = hu.day_string(ref_day - dt.timedelta(days=1))
            yest_bar = [d for d in rec_d2["recentDays"] if d["date"] == yest_str][0]
            expect(
                rec_d2.get("todayTotalTokens") == 0 and yest_bar["messageCount"] == 1000,
                f"Tier 2 #4a1: observed assistant messages in range used without boundary cliff-fall (today={rec_d2.get('todayTotalTokens')}, yest={yest_bar['messageCount']})",
            )

        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL, _compressed_summary INTEGER)")
            d1_noon = hu.day_start_epoch(ref_day - dt.timedelta(days=1)) + 43200.0
            d2_noon = hu.day_start_epoch(ref_day) + 43200.0
            d2_end_utc = dt.datetime.fromtimestamp(d2_noon + 3600.0, tz=dt.timezone.utc)
            # s_nomsg: zero usable assistant messages in [row_first_day, row_last_day] -> still falls back to uniform span (500/500).
            c.execute("INSERT INTO messages VALUES ('s_nomsg', 'user', ?, 0)", (d1_noon,))
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_nomsg','m1','nous','',1000,0,0,0,0,0.01,NULL,'estimated',?,?,2,'ordinary')",
                (d1_noon, d2_noon),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_nomsg = hu.build_record(now=d2_end_utc)
            yest_str = hu.day_string(ref_day - dt.timedelta(days=1))
            yest_bar = [d for d in rec_nomsg["recentDays"] if d["date"] == yest_str][0]
            expect(
                rec_nomsg.get("todayTotalTokens") == 500 and yest_bar["messageCount"] == 500,
                f"Tier 2 #4a1b: zero assistant messages in range still falls back to span (today={rec_nomsg.get('todayTotalTokens')}, yest={yest_bar['messageCount']})",
            )

        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL, _compressed_summary INTEGER)")
            d1_noon = hu.day_start_epoch(ref_day - dt.timedelta(days=1)) + 43200.0
            d2_noon = hu.day_start_epoch(ref_day) + 43200.0
            d2_end_utc = dt.datetime.fromtimestamp(d2_noon + 3600.0, tz=dt.timezone.utc)
            c.execute("INSERT INTO messages VALUES ('s2', 'assistant', ?, 0)", (d1_noon,))
            for i in range(9):
                c.execute("INSERT INTO messages VALUES ('s2', 'assistant', ?, 1)", (d1_noon + i + 1,))
            c.execute("INSERT INTO messages VALUES ('s2', 'assistant', ?, 0)", (d2_noon,))
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s2','m1','nous','',1000,0,0,0,0,0.01,NULL,'estimated',?,?,2,'ordinary')",
                (d1_noon, d2_noon),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_cs = hu.build_record(now=d2_end_utc)
            expect(
                rec_cs.get("todayTotalTokens") == 500,
                f"Tier 2 #4a2: _compressed_summary rows excluded from message_day_weights (today={rec_cs.get('todayTotalTokens')}, want 500)",
            )

        print("Tier 2 #4b: near-midnight future clock skew clamping (+60s->today, +1000s->invalid) and non-NULL invalid first_seen/last_seen")
        near_mid_ts = hu.day_start_epoch(ref_day + dt.timedelta(days=1)) - 30.0  # 23:59:30 local on ref_day
        near_mid_utc = dt.datetime.fromtimestamp(near_mid_ts, tz=dt.timezone.utc)
        tomorrow_str = hu.day_string(ref_day + dt.timedelta(days=1))
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_skew','m1','nous','',500,0,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
                (near_mid_ts + 60.0, near_mid_ts + 60.0),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_sk = hu.build_record(now=near_mid_utc)
            expect(
                rec_sk.get("todayTotalTokens") == 500
                and hu.day_string(ref_day) in rec_sk["activeDates"]
                and tomorrow_str not in rec_sk["activeDates"]
                and rec_sk["details"]["truncated"] is False
                and rec_sk["details"]["warnings"] == [],
                f"Tier 2 #4b1: +60s near-midnight skew clamped to today (today={rec_sk.get('todayTotalTokens')}, dates={rec_sk['activeDates']}, warns={rec_sk['details']['warnings']})",
            )

            # +1000s exceeds 300s skew tolerance -> rejected + invalid_timestamp
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_far','m1','nous','',200,0,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
                (near_mid_ts + 1000.0, near_mid_ts + 1000.0),
            )
            c.commit()
            c.close()
            rec_far = hu.build_record(now=near_mid_utc)
            expect(
                tomorrow_str not in rec_far["activeDates"]
                and rec_far["details"]["truncated"] is True
                and "invalid_timestamp" in rec_far["details"]["warnings"],
                f"Tier 2 #4b2: +1000s future timestamp rejected with invalid_timestamp (dates={rec_far['activeDates']}, warns={rec_far['details']['warnings']})",
            )

        # Non-NULL invalid first_seen with valid last_seen still flags truncated + invalid_timestamp
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_half','m1','nous','',200,0,0,0,0,0.01,NULL,'estimated',-100,?,1,'ordinary')",
                (ref_ts,),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_half = hu.build_record(now=ref_utc)
            expect(
                rec_half.get("todayTotalTokens") == 200
                and rec_half["details"]["truncated"] is True
                and "invalid_timestamp" in rec_half["details"]["warnings"],
                f"Tier 2 #4b3: invalid non-NULL first_seen with valid last_seen flags invalid_timestamp (today={rec_half.get('todayTotalTokens')}, warns={rec_half['details']['warnings']})",
            )

        print("Tier 2 #5: serialize_record stage-1 modelUsage folding, stage-2 key pop, and deterministic top-N overflow")
        # 5a: stage-1 folding reconciles modelUsage totals exactly and preserves partialComponents.
        s1_models = {
            f"model-{'x' * 90}-{i:02d}": {
                "inputTokens": 100,
                "outputTokens": 10 if i != 63 else None,
                "cacheReadInputTokens": 0,
                "cacheCreationInputTokens": 0,
            }
            for i in range(64)
        }
        s1_record = {
            "schemaVersion": 1,
            "id": "hermes",
            "name": "Hermes Agent",
            "todayTotalTokens": 6400,
            "todayTokensByModel": {k: 100 for k in s1_models},
            "modelUsage": s1_models,
            "activeDates": ["2026-06-15"] * 365,
            "details": {
                "truncated": False,
                "saturated": False,
                "warnings": [],
                "totals": {"tokens": 6400},
                "providers": {f"p-{i}": {"rows": 1, "note": "z" * 4000} for i in range(60)},
                "tasks": {},
            },
        }
        s1_payload = hu.serialize_record(s1_record)
        s1_parsed = json.loads(s1_payload)
        s1_mu = s1_parsed["modelUsage"]
        s1_in_sum = sum(v["inputTokens"] for v in s1_mu.values())
        s1_out_sum = sum(v["outputTokens"] for v in s1_mu.values())
        expect(
            len(s1_mu) == 32
            and "other" in s1_mu
            and s1_in_sum == 6400
            and s1_out_sum == 630
            and s1_mu["other"].get("partialComponents") == ["outputTokens"]
            and s1_parsed["details"]["truncated"] is True
            and "payload_truncated" in s1_parsed["details"]["warnings"]
            and "model_buckets_folded" in s1_parsed["details"]["warnings"],
            f"Tier 2 #5a: stage-1 folded 64->32 models with exact reconciliation (len={len(s1_mu)}, in={s1_in_sum}, out={s1_out_sum}, other={s1_mu.get('other')}, w={s1_parsed['details']['warnings']})",
        )

        # 5b: stage-2 pops modelUsage instead of emitting {}.
        s2_record = {
            "schemaVersion": 1,
            "id": "hermes",
            "name": "Hermes Agent",
            "todayTotalTokens": 6400,
            "todayTokensByModel": {f"m-{'y' * 100}-{i:02d}": 100 for i in range(64)},
            "modelUsage": {
                f"m-{'y' * 100}-{i:02d}": {
                    "inputTokens": 100,
                    "outputTokens": 0,
                    "cacheReadInputTokens": 0,
                    "cacheCreationInputTokens": 0,
                }
                for i in range(64)
            },
            "activeDates": ["2026-06-15"] * 365,
            "details": {
                "truncated": False,
                "saturated": False,
                "warnings": [],
                "totals": {"tokens": 6400},
                "providers": {"big": {"note": "q" * 255_000}},
                "tasks": {},
            },
        }
        s2_payload = hu.serialize_record(s2_record)
        s2_parsed = json.loads(s2_payload)
        expect(
            "modelUsage" not in s2_parsed
            and "todayTokensByModel" not in s2_parsed
            and s2_parsed["activeDates"] == []
            and s2_parsed["details"]["truncated"] is True
            and "payload_truncated" in s2_parsed["details"]["warnings"],
            f"Tier 2 #5b: stage-2 popped modelUsage key instead of emitting {{}} (has_mu={'modelUsage' in s2_parsed}, w={s2_parsed['details']['warnings']})",
        )

        # 5c: deterministic top-N overflow for models (>64), providers (>64), tasks (>32), including existing 'other'.
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            # Insert 65 tiny newer rows (including one already named 'other') + 1 huge OLDER row last!
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_oth','other','other','',5,0,0,0,0,0.01,NULL,'estimated',?,?,1,'other')",
                (ref_ts, ref_ts),
            )
            for i in range(65):
                c.execute(
                    "INSERT INTO session_model_usage VALUES (?,?,?,'',10,0,0,0,0,0.01,NULL,'estimated',?,?,1,?)",
                    (f"s_t{i}", f"tiny-m-{i:02d}", f"tiny-p-{i:02d}", ref_ts - i, ref_ts - i, f"tiny-task-{i:02d}"),
                )
            # Huge older bucket — must be ranked #1 despite oldest last_seen!
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_big','giant-model','giant-provider','',500000,0,0,0,0,5.0,NULL,'estimated',?,?,10,'giant-task')",
                (ref_ts - 10000, ref_ts - 10000),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_top = hu.build_record(now=ref_utc)
            mu_top = rec_top["modelUsage"]
            pu_top = rec_top["providerUsage"]
            dp_top = rec_top["details"]["providers"]
            dt_top = rec_top["details"]["tasks"]
            expected_total = 5 + 65 * 10 + 500000
            expect(
                len(mu_top) == hu.MAX_MODELS
                and "giant-model" in mu_top
                and mu_top["giant-model"]["inputTokens"] == 500000
                and sum(v["inputTokens"] for v in mu_top.values()) == expected_total,
                f"Tier 2 #5c1: deterministic model top-64 kept giant-model and reconciled {expected_total} (len={len(mu_top)}, sum={sum(v['inputTokens'] for v in mu_top.values())})",
            )
            expect(
                len(pu_top) == hu.MAX_MODELS
                and set(pu_top.keys()) == set(dp_top.keys())
                and "giant-provider" in pu_top
                and pu_top["giant-provider"]["tokens"] == 500000
                and sum(v["tokens"] for v in pu_top.values()) == expected_total,
                f"Tier 2 #5c2: deterministic provider top-64 kept giant-provider in lockstep with details.providers (len={len(pu_top)}, sum={sum(v['tokens'] for v in pu_top.values())})",
            )
            expect(
                len(dt_top) == hu.MAX_TASKS
                and "giant-task" in dt_top
                and dt_top["giant-task"]["tokens"] == 500000
                and sum(v["tokens"] for v in dt_top.values()) == expected_total,
                f"Tier 2 #5c3: deterministic task top-32 kept giant-task and reconciled {expected_total} (len={len(dt_top)}, sum={sum(v['tokens'] for v in dt_top.values())})",
            )
            warns_top = set(rec_top["details"]["warnings"])
            expect(
                rec_top["details"]["truncated"] is True
                and {"model_buckets_folded", "provider_buckets_folded", "task_buckets_folded"}.issubset(warns_top),
                f"Tier 2 #5c4: overflow folding emitted all 3 *_buckets_folded warnings ({sorted(warns_top)})",
            )

        print("Tier 2 #6: details.warnings & details.stores + Blind Spot #3 optional-token NULLs do not trigger false omission truncation")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',100,50,NULL,NULL,NULL,0.01,NULL,'estimated',?,?,1,'ordinary')",
                (ref_ts, ref_ts),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_opt = hu.build_record(now=ref_utc)
            expect(
                rec_opt["details"]["truncated"] is False
                and rec_opt["details"]["warnings"] == ["missing_optional_tokens"]
                and rec_opt["details"]["stores"] == {"found": 1, "scanned": 1, "failed": 0},
                f"Tier 2 #6a: optional-only cache/reasoning NULLs emit missing_optional_tokens with truncated=False ({rec_opt['details']})",
            )
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',100,NULL,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
                (ref_ts, ref_ts),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_core = hu.build_record(now=ref_utc)
            expect(
                rec_core["details"]["truncated"] is True
                and "missing_core_tokens" in rec_core["details"]["warnings"]
                and rec_core["details"]["stores"] == {"found": 1, "scanned": 1, "failed": 0},
                f"Tier 2 #6b: core output_tokens NULL emits missing_core_tokens with truncated=True ({rec_core['details']})",
            )

        # ------------------------------------------------------------------
        # Tier 3 Regression Tests
        # ------------------------------------------------------------------
        from contextlib import contextmanager as _contextmanager

        def probe_quota_parent() -> tuple[str, bool]:
            """Return `(parent_dir, sandbox_blocks_root_openat)` for quota_io filesystem tests.

            Probes raw `os.open` from `/` directly (never calling `quota_io.directory()`),
            so real bugs in `quota_io.directory()` are never hidden behind a test fallback.
            `sandbox_blocks_root_openat` is True ONLY if the kernel/Seatbelt rejects raw
            `openat('/', ...)` with EPERM.
            """
            import errno as _errno
            import stat as _stat

            flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
            euid = os.geteuid()
            saw_eperm = False
            for cand in (os.path.realpath(tempfile.gettempdir()), os.path.realpath(str(REPO_ROOT))):
                p = Path(cand)
                if not p.is_absolute():
                    continue
                fds: list[int] = []
                try:
                    root_fd = os.open("/", flags)
                    fds.append(root_fd)
                    s_root = os.fstat(root_fd)
                    if s_root.st_mode & 0o022 or s_root.st_uid not in (0, euid):
                        continue
                    ok = True
                    for idx_part, part in enumerate(p.parts[1:]):
                        fd = os.open(part, flags, dir_fd=fds[-1])
                        fds.append(fd)
                        st = os.fstat(fd)
                        is_final = idx_part == len(p.parts) - 2
                        allowed_uids = (euid,) if is_final else (0, euid)
                        if not _stat.S_ISDIR(st.st_mode) or (st.st_mode & 0o022) or st.st_uid not in allowed_uids:
                            ok = False
                            break
                    if ok:
                        return cand, False
                except OSError as exc:
                    if exc.errno == _errno.EPERM:
                        saw_eperm = True
                    continue
                finally:
                    for fd in reversed(fds):
                        os.close(fd)
            return os.path.realpath(tempfile.gettempdir()), saw_eperm

        quota_parent, sandbox_blocks_root_openat = probe_quota_parent()

        @_contextmanager
        def _scoped_nofollow_directory(base_root: str):
            """Test-only directory() wrapper used ONLY when Seatbelt blocks raw openat from `/` with EPERM."""
            base_path = Path(base_root)
            real_directory = hu.quota_io.directory

            @_contextmanager
            def _dir_impl(path, create=False):
                raw_path = os.fspath(path)
                if isinstance(raw_path, bytes):
                    if b"\x00" in raw_path:
                        raise OSError("unsafe path")
                    raw_path = os.fsdecode(raw_path)
                if not raw_path or "\x00" in raw_path:
                    raise OSError("unsafe path")
                p = Path(raw_path)
                if not p.is_absolute() or ".." in p.parts:
                    raise OSError("unsafe path")
                rel = p.relative_to(base_path)
                fds = []
                edges = []
                flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC

                def _check(fd, final=False):
                    s = os.fstat(fd)
                    if not os.path.isdir(base_root) or s.st_nlink < 1 or s.st_mode & 0o022:
                        raise OSError("unsafe directory")
                    if s.st_uid not in ((os.geteuid(),) if final else (0, os.geteuid())):
                        raise OSError("foreign directory")
                    return s

                try:
                    fds.append(os.open(str(base_path), flags))
                    _check(fds[-1])
                    for name in rel.parts:
                        parent = fds[-1]
                        try:
                            fd = os.open(name, flags, dir_fd=parent)
                        except FileNotFoundError:
                            if not create:
                                raise
                            try:
                                os.mkdir(name, 0o700, dir_fd=parent)
                            except FileExistsError:
                                pass
                            fd = os.open(name, flags, dir_fd=parent)
                        fds.append(fd)
                        _check(fd)
                        edges.append((parent, name, fd))
                    _check(fds[-1], True)

                    def _verify():
                        for parent, name, fd in edges:
                            s = _check(fd)
                            linked = os.stat(name, dir_fd=parent, follow_symlinks=False)
                            if (s.st_dev, s.st_ino) != (linked.st_dev, linked.st_ino):
                                raise OSError("directory changed")
                        _check(fds[-1], True)

                    _verify()
                    yield fds[-1], _verify
                finally:
                    for fd in reversed(fds):
                        os.close(fd)

            if not sandbox_blocks_root_openat:
                yield
                return
            hu.quota_io.directory = _dir_impl
            try:
                yield
            finally:
                hu.quota_io.directory = real_directory

        print("Tier 3 #1: quota_io.py validation, TTL/expiry, 5s clock skew, nous/openrouter USD, crossed resetAt, atomic_write/read_snapshot, O_NOFOLLOW, depth/int ceilings")
        qio = hu.quota_io
        q_now = 1750000000.0

        def make_snap(provider: str = "nous", **overrides) -> dict:
            base = {
                "schemaVersion": 1,
                "provider": provider,
                "scope": "account",
                "accountSelection": qio.SELECTION,
                "fetchedAt": q_now,
                "expiresAt": q_now + qio.TTL,
                "source": "hermes-account-usage",
                "plan": "pro",
                "windows": [
                    {"label": "5h", "usedPercent": 25, "remainingPercent": 75, "resetAt": q_now + 3600}
                ],
                "available": True,
                "status": "observed",
                "accessStatus": "allowed",
            }
            base.update(overrides)
            return base

        # 1a: basic validation + TTL/expiry boundaries + 5s clock skew grace window
        v_ok = qio.validate(make_snap(), "nous", q_now)
        expect(v_ok is not None and v_ok["available"] is True, "Tier 3 #1a1: valid snapshot accepted")
        v_skew_in = qio.validate(make_snap(fetchedAt=q_now + 5.0, expiresAt=q_now + 5.0 + qio.TTL), "nous", q_now)
        expect(v_skew_in is not None, "Tier 3 #1a2: +5s clock skew accepted by SKEW=5 grace window")
        v_skew_out = qio.validate(make_snap(fetchedAt=q_now + 5.001, expiresAt=q_now + 5.001 + qio.TTL), "nous", q_now)
        expect(v_skew_out is None, "Tier 3 #1a3: +5.001s clock skew rejected")
        v_expired = qio.validate(make_snap(fetchedAt=q_now - qio.TTL, expiresAt=q_now), "nous", q_now)
        expect(v_expired is None, "Tier 3 #1a4: snapshot at exact expiresAt rejected")
        v_over_ttl = qio.validate(make_snap(fetchedAt=q_now, expiresAt=q_now + qio.TTL + 1), "nous", q_now)
        expect(v_over_ttl is None, "Tier 3 #1a5: snapshot exceeding fetched + TTL rejected")
        v_inverted = qio.validate(make_snap(fetchedAt=q_now + 4.0, expiresAt=q_now + 3.0), "nous", q_now)
        expect(v_inverted is None, "Tier 3 #1a6: inverted expiresAt <= fetchedAt inside skew window rejected")

        # 1b: nous and openrouter USD credits allowed; anthropic/codex USD rejected
        v_nous_usd = qio.validate(make_snap("nous", windows=[], remainingUsd=12.5, currency="USD"), "nous", q_now)
        v_or_usd = qio.validate(make_snap("openrouter", windows=[], remainingUsd=42.75, currency="USD"), "openrouter", q_now)
        v_anth_usd = qio.validate(make_snap("anthropic", windows=[], remainingUsd=10.0, currency="USD"), "anthropic", q_now)
        v_codex_usd = qio.validate(make_snap("openai-codex", windows=[], remainingUsd=10.0, currency="USD"), "openai-codex", q_now)
        expect(
            v_nous_usd is not None and v_nous_usd["remainingUsd"] == 12.5
            and v_or_usd is not None and v_or_usd["remainingUsd"] == 42.75
            and v_anth_usd is None and v_codex_usd is None,
            f"Tier 3 #1b: USD remainingUsd allowed for nous & openrouter only (nous={v_nous_usd is not None}, or={v_or_usd is not None}, anth={v_anth_usd is not None}, codex={v_codex_usd is not None})",
        )

        # 1c: crossed resetAt contract preserved (reset <= now dropped; reset None kept)
        v_reset = qio.validate(
            make_snap(
                "anthropic",
                windows=[
                    {"label": "passed", "usedPercent": 80, "remainingPercent": 20, "resetAt": q_now - 1},
                    {"label": "nil-reset", "usedPercent": 10, "remainingPercent": 90, "resetAt": None},
                ],
            ),
            "anthropic",
            q_now,
        )
        expect(
            v_reset is not None
            and len(v_reset["windows"]) == 1
            and v_reset["windows"][0]["label"] == "nil-reset"
            and v_reset["available"] is True,
            f"Tier 3 #1c1: crossed resetAt window dropped while None resetAt retained ({v_reset})",
        )
        v_all_passed = qio.validate(
            make_snap(
                "anthropic",
                windows=[{"label": "passed", "usedPercent": 80, "remainingPercent": 20, "resetAt": q_now}],
            ),
            "anthropic",
            q_now,
        )
        expect(
            v_all_passed is not None
            and v_all_passed["windows"] == []
            and v_all_passed["available"] is False
            and v_all_passed["status"] == "unavailable",
            f"Tier 3 #1c2: all-crossed windows flip snapshot to unavailable ({v_all_passed})",
        )

        # 1d: atomic_write + read_snapshot round-trip, partial os.read loop, O_NOFOLLOW symlink rejection, depth/int ceilings
        with tempfile.TemporaryDirectory(dir=quota_parent) as qtd:
            with _scoped_nofollow_directory(qtd):
                qdir = Path(qtd) / "usage-export"
                t_snap = time.time()
                snap_or = make_snap("openrouter", windows=[], remainingUsd=9.99, currency="USD", fetchedAt=t_snap, expiresAt=t_snap + qio.TTL)
                qio.write_snapshot(qdir, "openrouter", snap_or)
                read_back = qio.read_snapshot(qdir, "openrouter", snap_or["fetchedAt"])
                expect(
                    read_back is not None and read_back["remainingUsd"] == 9.99 and read_back["provider"] == "openrouter",
                    f"Tier 3 #1d1: write_snapshot + read_snapshot round-trip succeeded ({read_back})",
                )

                # Simulate short POSIX os.read() returning 17 bytes at a time
                real_os_read = os.read
                read_calls = {"n": 0}

                def _short_read(fd: int, n: int) -> bytes:
                    read_calls["n"] += 1
                    return real_os_read(fd, min(n, 17))

                os.read = _short_read
                try:
                    short_back = qio.read_snapshot(qdir, "openrouter", snap_or["fetchedAt"])
                finally:
                    os.read = real_os_read
                expect(
                    short_back is not None and short_back["remainingUsd"] == 9.99 and read_calls["n"] > 5,
                    f"Tier 3 #1d2: read_snapshot looped short os.read cleanly ({read_calls['n']} reads)",
                )

                # O_NOFOLLOW symlink rejection (directory symlink AND file symlink)
                sym_dir = Path(qtd) / "sym-export"
                os.symlink(qdir, sym_dir)
                expect(
                    qio.read_snapshot(sym_dir, "openrouter", snap_or["fetchedAt"]) is None,
                    "Tier 3 #1d3: O_NOFOLLOW rejects symlinked snapshot directory",
                )
                os.symlink(qdir / "openrouter.json", qdir / "nous.json")
                expect(
                    qio.read_snapshot(qdir, "nous", snap_or["fetchedAt"]) is None,
                    "Tier 3 #1d4: O_NOFOLLOW rejects symlinked snapshot file",
                )

                # Depth ceiling (>6) and integer length ceiling (>16 digits)
                qio.atomic_write(qdir, "anthropic.json", b"[[[[[[[1]]]]]]]")
                expect(
                    qio.read_snapshot(qdir, "anthropic", q_now) is None,
                    "Tier 3 #1d5: JSON nesting depth >6 rejected before parse",
                )
                huge_int_payload = json.dumps(make_snap("anthropic")).replace("3600", "9" * 20).encode()
                qio.atomic_write(qdir, "anthropic.json", huge_int_payload)
                expect(
                    qio.read_snapshot(qdir, "anthropic", q_now) is None,
                    "Tier 3 #1d6: >16-digit JSON integer rejected by integer ceiling",
                )

        print("Tier 3 #2: streaming >20k rows without ORDER BY prevents mixed-type displacement + monkeypatched MAX_USAGE_ROWS cap")
        with tempfile.TemporaryDirectory() as td:
            db_stream = Path(td) / "state.db"
            c = sqlite3.connect(db_stream)
            c.execute(full_usage_ddl)
            old_ts_txt = str(ref_ts - 86400 * 30)
            old_ts_ms = (ref_ts - 86400 * 20) * 1000.0
            # Insert 12,000 old TEXT rows + 12,000 old ms rows + 1 today numeric-second row (24,001 > old 20k cap!)
            stream_rows = [
                (f"s_txt_{i}", "m_old", "nous", "", 10, 0, 0, 0, 0, 0.0, None, "estimated", old_ts_txt, old_ts_txt, 1, "ordinary")
                for i in range(12000)
            ] + [
                (f"s_ms_{i}", "m_old", "nous", "", 10, 0, 0, 0, 0, 0.0, None, "estimated", old_ts_ms, old_ts_ms, 1, "ordinary")
                for i in range(12000)
            ] + [
                ("s_today_num", "m_today", "nous", "", 777, 0, 0, 0, 0, 0.01, None, "estimated", ref_ts, ref_ts, 1, "ordinary")
            ]
            c.executemany("INSERT INTO session_model_usage VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", stream_rows)
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_stream = hu.build_record(now=ref_utc)
            expect(
                rec_stream is not None
                and rec_stream.get("todayTotalTokens") == 777
                and rec_stream["details"]["totals"]["tokens"] == 24000 * 10 + 777
                and rec_stream["details"]["totals"]["rows"] == 24001
                and rec_stream["details"]["truncated"] is False
                and "usage_rows_capped" not in rec_stream["details"]["warnings"],
                f"Tier 3 #2a: 24,001 mixed TEXT/ms/sec rows streamed cleanly without displacement or truncation "
                f"(today={rec_stream.get('todayTotalTokens') if rec_stream else None}, tot={rec_stream['details']['totals']['tokens'] if rec_stream else None}, rows={rec_stream['details']['totals']['rows'] if rec_stream else None})",
            )

            # Monkeypatch MAX_USAGE_ROWS to verify safety cap + usage_rows_capped warning
            orig_max_rows = hu.MAX_USAGE_ROWS
            try:
                hu.MAX_USAGE_ROWS = 50
                rec_cap = hu.build_record(now=ref_utc)
            finally:
                hu.MAX_USAGE_ROWS = orig_max_rows
            expect(
                rec_cap is not None
                and rec_cap["details"]["totals"]["rows"] == 50
                and rec_cap["details"]["truncated"] is True
                and "usage_rows_capped" in rec_cap["details"]["warnings"],
                f"Tier 3 #2b: monkeypatched MAX_USAGE_ROWS=50 caps rows and flags usage_rows_capped "
                f"(rows={rec_cap['details']['totals']['rows'] if rec_cap else None}, warns={rec_cap['details']['warnings'] if rec_cap else None})",
            )

        print("Tier 3 #3: single-day & old multi-day rows skip message_day_weights(); multi-column sessions indexes avoid full scan")
        # 3a: verify message_day_weights is NOT called for single-day or >7d-old multi-day rows
        conn_skip = make_memory_conn()
        old_d1 = ref_ts - 86400 * 25
        old_d2 = ref_ts - 86400 * 20
        conn_skip.execute("INSERT INTO messages VALUES ('s_single', 'assistant', ?)", (ref_ts,))
        conn_skip.execute("INSERT INTO messages VALUES ('s_old_multi', 'assistant', ?)", (old_d1,))
        conn_skip.execute("INSERT INTO messages VALUES ('s_old_multi', 'assistant', ?)", (old_d2,))
        conn_skip.execute(
            "INSERT INTO session_model_usage VALUES ('s_single','m1','nous','',300,0,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
            (ref_ts, ref_ts),
        )
        conn_skip.execute(
            "INSERT INTO session_model_usage VALUES ('s_old_multi','m1','nous','',400,0,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
            (old_d1, old_d2),
        )
        mw_calls: list[list[str]] = []
        orig_mw = hu.message_day_weights

        def _spy_mw(conn, session_ids, acc=None, now_epoch=None):
            ids_list = list(session_ids)
            mw_calls.append(ids_list)
            return orig_mw(conn, ids_list, acc, now_epoch=now_epoch)

        hu.message_day_weights = _spy_mw
        try:
            acc_skip = hu.Accumulator()
            hu.scan_store(conn_skip, acc_skip, today=ref_day, now_epoch=ref_ts)
        finally:
            hu.message_day_weights = orig_mw
        conn_skip.close()
        expect(
            mw_calls == [] and hu.round_scaled_tokens(acc_skip.today_total_tokens_scaled) == 300,
            f"Tier 3 #3a: single-day & old multi-day rows completely skipped message_day_weights (calls={mw_calls}, today={hu.round_scaled_tokens(acc_skip.today_total_tokens_scaled)})",
        )

        # 3b: multi-column sessions index selection (started_at + ended_at + last_activity_at)
        # Verify BOTH (1) direct _window_rows_multi seeks on 400k rows under NO_SCAN_CAP (12k VM ops),
        # and (2) end-to-end scan_store() exact deduplication without double-counting.
        with tempfile.TemporaryDirectory() as td:
            db_msess = Path(td) / "state.db"
            c = sqlite3.connect(db_msess)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL, ended_at REAL, last_activity_at REAL)")
            c.execute("CREATE INDEX idx_s_start ON sessions(started_at)")
            c.execute("CREATE INDEX idx_s_end ON sessions(ended_at)")
            c.execute("CREATE INDEX idx_s_last ON sessions(last_activity_at)")
            old_base = 1700000000.0
            srows = [(f"old_{i}", old_base + i, old_base + i + 10, old_base + i + 20) for i in range(400000)]
            # 1: both last_activity_at AND started_at today -> must count ONCE (no double-count!)
            srows.append(("today_both", ref_ts - 60, ref_ts - 30, ref_ts))
            # 2: last_activity_at NULL, ended_at today -> counted via ended_at index
            srows.append(("today_ended", old_base, ref_ts, None))
            # 3: last_activity_at & ended_at NULL, started_at today -> counted via started_at index
            srows.append(("today_started", ref_ts, None, None))
            # 4: started_at today, but last_activity_at yesterday -> first valid ts is yesterday, NOT today!
            srows.append(("yest_last", ref_ts, None, ref_ts - 86400))
            c.executemany("INSERT INTO sessions VALUES (?,?,?,?)", srows)
            c.commit()
            c.close()

            conn_seek = hu.connect(db_msess)
            hu._register_sql_helpers(conn_seek)
            hu._register_day_window(conn_seek, ref_ts, day_start, day_end)
            m_clauses, m_params = hu._window_rows_multi(
                conn_seek, "sessions", ["last_activity_at", "ended_at", "started_at"],
                ref_ts, day_start, day_end,
            )
            conn_seek.set_progress_handler(lambda: 1, NO_SCAN_CAP)
            try:
                seek_n = conn_seek.execute(
                    "SELECT COUNT(*) AS n FROM (" + " UNION ALL ".join(f"SELECT 1 {cl}" for cl in m_clauses) + ")",
                    m_params,
                ).fetchone()["n"]
            finally:
                conn_seek.set_progress_handler(None, 0)
            conn_seek.close()
            expect(
                len(m_clauses) == 9 and all("INDEXED BY" in cl for cl in m_clauses) and seek_n == 3,
                f"Tier 3 #3b1: 400k 3-timestamp-col sessions answered exact n=3 under {NO_SCAN_CAP:,} VM-op cap via 9 INDEXED BY seeks (got clauses={len(m_clauses)}, n={seek_n})",
            )

        with tempfile.TemporaryDirectory() as td:
            db_msess2 = Path(td) / "state.db"
            c = sqlite3.connect(db_msess2)
            c.execute("CREATE TABLE sessions (id TEXT, started_at REAL, ended_at REAL, last_activity_at REAL)")
            c.execute("CREATE INDEX idx_s_start ON sessions(started_at)")
            c.execute("CREATE INDEX idx_s_end ON sessions(ended_at)")
            c.execute("CREATE INDEX idx_s_last ON sessions(last_activity_at)")
            old_base = 1700000000.0
            srows2 = [(f"old_{i}", old_base + i, old_base + i + 10, old_base + i + 20) for i in range(10000)]
            srows2 += [
                ("today_both", ref_ts - 60, ref_ts - 30, ref_ts),
                ("today_ended", old_base, ref_ts, None),
                ("today_started", ref_ts, None, None),
                ("yest_last", ref_ts, None, ref_ts - 86400),
            ]
            c.executemany("INSERT INTO sessions VALUES (?,?,?,?)", srows2)
            c.commit()
            c.close()
            conn_ms = hu.connect(db_msess2)
            acc_ms = hu.Accumulator()
            hu.scan_store(conn_ms, acc_ms, today=ref_day, now_epoch=ref_ts)
            conn_ms.close()
            expect(
                acc_ms.has_sessions_section is True
                and acc_ms.has_today_sessions is True
                and acc_ms.today_sessions == 3
                and acc_ms.total_sessions == 10004
                and acc_ms.truncated is False,
                f"Tier 3 #3b2: end-to-end scan_store on 3-timestamp-col indexed sessions returned exact today_sessions=3 "
                f"(today={acc_ms.today_sessions}, total={acc_ms.total_sessions}, trunc={acc_ms.truncated})",
            )

        print("Tier 3 #4: --limits-only skips SQLite scanning and emits valid minimal UsageRecord with fresh accounts")
        with tempfile.TemporaryDirectory(dir=quota_parent) as td:
            # Put a corrupt state.db alongside a valid openrouter quota snapshot to prove SQLite is never touched!
            (Path(td) / "state.db").write_bytes(b"corrupt sqlite bytes that would fail if opened")
            now_live = time.time()
            snap_live = make_snap("openrouter", windows=[], remainingUsd=25.5, currency="USD", fetchedAt=now_live, expiresAt=now_live + qio.TTL)
            with _scoped_nofollow_directory(td):
                qio.write_snapshot(Path(td) / "usage-export", "openrouter", snap_live)
                os.environ["HERMES_HOME"] = td
                rec_lim = hu.build_record(now=dt.datetime.fromtimestamp(now_live, tz=dt.timezone.utc), limits_only=True)
            expect(
                rec_lim is not None
                and rec_lim["id"] == "hermes"
                and rec_lim["name"] == "Hermes Agent"
                and rec_lim["schemaVersion"] == 1
                and rec_lim["hasLocalStats"] is False
                and rec_lim["details"]["truncated"] is False
                and rec_lim["details"]["stores"] == {"found": 0, "scanned": 0, "failed": 0}
                and len(rec_lim["accounts"]) == 1
                and rec_lim["accounts"][0]["provider"] == "openrouter"
                and rec_lim["accounts"][0]["remainingUsd"] == 25.5
                and "todayTotalTokens" not in rec_lim
                and "modelUsage" not in rec_lim,
                f"Tier 3 #4a: build_record(limits_only=True) skipped corrupt SQLite and emitted valid quota-only record ({rec_lim})",
            )
            proc_lim = subprocess.run(
                [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--limits-only"],
                env={**os.environ, "HERMES_HOME": td},
                capture_output=True,
                text=True,
            )
            expect(
                proc_lim.returncode == 0,
                f"Tier 3 #4b: CLI --limits-only exited 0 (stderr={proc_lim.stderr.strip()})",
            )
            if proc_lim.returncode == 0:
                cli_lim = json.loads(proc_lim.stdout)
                accounts_ok = (
                    len(cli_lim.get("accounts") or []) == 1
                    and cli_lim["accounts"][0]["provider"] == "openrouter"
                    and cli_lim["accounts"][0]["remainingUsd"] == 25.5
                )
                expect(
                    cli_lim["id"] == "hermes"
                    and cli_lim["name"] == "Hermes Agent"
                    and cli_lim["schemaVersion"] == 1
                    and cli_lim["hasLocalStats"] is False
                    and cli_lim["details"]["truncated"] is False
                    and cli_lim["details"]["stores"] == {"found": 0, "scanned": 0, "failed": 0}
                    and accounts_ok,
                    f"Tier 3 #4c: CLI --limits-only output cleanly loaded openrouter account ({cli_lim['details']}, accounts={cli_lim.get('accounts')})",
                )

        print("Tier 3 #5: modelUsage.reasoningTokens, details.totals.cacheWrite, stage-1 folding, and reasoning-only rows")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m_full','anthropic','',1000,400,200,150,300,0.05,NULL,'estimated',?,?,2,'coding')",
                (ref_ts, ref_ts),
            )
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s2','m_full','anthropic','',500,100,0,50,NULL,0.02,NULL,'estimated',?,?,1,'coding')",
                (ref_ts, ref_ts),
            )
            # Reasoning-only row with 0 core/cache
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s3','m_reas_zero','openai-codex','',0,0,0,0,250,0.0,NULL,'included',?,?,1,'ordinary')",
                (ref_ts, ref_ts),
            )
            # Reasoning-only row with NULL core/cache
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s4','m_reas_null','openai-codex','',NULL,NULL,NULL,NULL,125,0.0,NULL,'included',?,?,1,'ordinary')",
                (ref_ts, ref_ts),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_rc = hu.build_record(now=ref_utc)
            mu_rc = rec_rc["modelUsage"]
            tot_rc = rec_rc["details"]["totals"]
            expect(
                mu_rc["m_full"]["reasoningTokens"] == 300
                and mu_rc["m_full"].get("partialComponents") == ["reasoningTokens"]
                and mu_rc["m_reas_zero"]["reasoningTokens"] == 250
                and mu_rc["m_reas_null"]["reasoningTokens"] == 125
                and mu_rc["m_reas_null"]["inputTokens"] is None,
                f"Tier 3 #5a: modelUsage.reasoningTokens & reasoning-only rows preserved ({mu_rc})",
            )
            expect(
                tot_rc["reasoning"] == 675
                and tot_rc["cacheWrite"] == 200
                and tot_rc["cacheRead"] == 200
                and tot_rc["tokens"] == 2400,
                f"Tier 3 #5b: details.totals preserves reasoning=675, cacheWrite=200, and unchanged total=2400 ({tot_rc})",
            )

        # Stage-1 serialize_record folding preserves reasoningTokens exact sum and partialComponents
        s1_r_models = {
            f"model-{'r' * 90}-{i:02d}": {
                "inputTokens": 100,
                "outputTokens": 20,
                "cacheReadInputTokens": 0,
                "cacheCreationInputTokens": 10,
                "reasoningTokens": 5 if i != 63 else None,
            }
            for i in range(64)
        }
        s1_r_record = {
            "schemaVersion": 1,
            "id": "hermes",
            "name": "Hermes Agent",
            "todayTotalTokens": 8320,
            "todayTokensByModel": {k: 130 for k in s1_r_models},
            "modelUsage": s1_r_models,
            "activeDates": ["2026-06-15"] * 365,
            "details": {
                "truncated": False,
                "saturated": False,
                "warnings": [],
                "totals": {"tokens": 8320, "cacheWrite": 640, "reasoning": 315},
                "providers": {f"p-{i}": {"rows": 1, "note": "z" * 4000} for i in range(60)},
                "tasks": {},
            },
        }
        s1_r_parsed = json.loads(hu.serialize_record(s1_r_record))
        s1_r_mu = s1_r_parsed["modelUsage"]
        expect(
            len(s1_r_mu) == 32
            and sum(v["reasoningTokens"] for v in s1_r_mu.values()) == 315
            and s1_r_mu["other"].get("partialComponents") == ["reasoningTokens"],
            f"Tier 3 #5c: stage-1 folded reasoningTokens cleanly with exact sum 315 ({s1_r_mu.get('other')})",
        )

        # Reasoning-only table schema (no input/output/cache columns at all)
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE session_model_usage (session_id TEXT, model TEXT, reasoning_tokens INTEGER, first_seen REAL, last_seen REAL)")
            c.execute("INSERT INTO session_model_usage VALUES ('s1', 'o3', 900, ?, ?)", (ref_ts, ref_ts))
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_ro = hu.build_record(now=ref_utc)
            expect(
                rec_ro is not None
                and rec_ro["hasLocalStats"] is True
                and rec_ro["modelUsage"]["o3"]["reasoningTokens"] == 900
                and rec_ro["details"]["totals"]["reasoning"] == 900
                and rec_ro["details"]["totals"]["tokens"] is None
                and rec_ro["details"]["totals"]["cacheWrite"] is None,
                f"Tier 3 #5d: reasoning-only table schema recognized without fabricating tokens ({rec_ro['details']['totals'] if rec_ro else None})",
            )

        print("Tier 3 #6: legacy sessions token fallback (only when session_model_usage does not exist)")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(
                "CREATE TABLE sessions ("
                "id TEXT, model TEXT, provider TEXT, input_tokens INTEGER, output_tokens INTEGER,"
                "cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER,"
                "estimated_cost_usd REAL, cost_status TEXT, started_at REAL, ended_at REAL)"
            )
            c.execute(
                "INSERT INTO sessions VALUES ('leg1', 'claude-sonnet', 'anthropic', 600, 300, 100, 50, 80, 0.04, 'estimated', ?, ?)",
                (ref_ts - 60, ref_ts),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_leg = hu.build_record(now=ref_utc)
            expect(
                rec_leg is not None
                and rec_leg["hasLocalStats"] is True
                and rec_leg.get("totalSessions") == 1
                and rec_leg.get("todayTotalTokens") == 1050
                and rec_leg["modelUsage"]["claude-sonnet"]["inputTokens"] == 600
                and rec_leg["modelUsage"]["claude-sonnet"]["reasoningTokens"] == 80
                and rec_leg["details"]["totals"]["cacheWrite"] == 50
                and rec_leg["providerUsage"]["anthropic"]["tokens"] == 1050,
                f"Tier 3 #6a: legacy sessions token columns parsed when session_model_usage absent ({rec_leg['details']['totals'] if rec_leg else None})",
            )

            # Now add an EMPTY session_model_usage table: must NOT fall back to sessions (zero double-counting!)
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.commit()
            c.close()
            rec_mod_empty = hu.build_record(now=ref_utc)
            expect(
                rec_mod_empty is not None
                and rec_mod_empty["details"]["totals"]["tokens"] == 0
                and rec_mod_empty["details"]["totals"]["rows"] == 0
                and rec_mod_empty.get("todayTotalTokens") == 0,
                f"Tier 3 #6b: modern DB with empty session_model_usage never falls back to sessions ({rec_mod_empty['details']['totals'] if rec_mod_empty else None})",
            )

            # Modern DB with BOTH tables populated: must count ONLY session_model_usage
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(
                "INSERT INTO session_model_usage VALUES ('leg1','claude-sonnet','anthropic','',200,100,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
                (ref_ts, ref_ts),
            )
            c.commit()
            c.close()
            rec_mod_both = hu.build_record(now=ref_utc)
            expect(
                rec_mod_both is not None
                and rec_mod_both["details"]["totals"]["tokens"] == 300
                and rec_mod_both.get("todayTotalTokens") == 300,
                f"Tier 3 #6c: modern DB with both tables counts only session_model_usage (no double-counting: {rec_mod_both['details']['totals']['tokens'] if rec_mod_both else None})",
            )

        print("Tier 3 #7: zero-token & cost-only span-fallback activeDays + multi-day idle-gap non-inflation")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            y_start = hu.day_start_epoch(ref_day - dt.timedelta(days=200)) + 3600.0
            y_end = hu.day_start_epoch(ref_day - dt.timedelta(days=20)) + 3600.0
            # Zero-token row spanning 180 days + cost-only row spanning 180 days -> activeDays must be 0!
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_zero','m1','nous','',0,0,0,0,0,0.0,NULL,'estimated',?,?,1,'ordinary')",
                (y_start, ref_ts),
            )
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_cost','m1','nous','',NULL,NULL,NULL,NULL,NULL,0.05,NULL,'estimated',?,?,1,'ordinary')",
                (y_start, ref_ts),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_z = hu.build_record(now=ref_utc)
            expect(
                rec_z is not None and rec_z.get("activeDays") == 0 and rec_z.get("activeDates") == [],
                f"Tier 3 #7a: zero-token & cost-only rows do not inflate activeDays (got activeDays={rec_z.get('activeDays') if rec_z else None})",
            )

            # Add a non-zero multi-day row spanning 180 days completely outside recent 7d -> activeDays == 2 (boundary days only, NOT 181!)
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_gap','m1','nous','',1000,0,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
                (y_start, y_end),
            )
            c.commit()
            c.close()
            rec_gap = hu.build_record(now=ref_utc)
            expect(
                rec_gap is not None
                and rec_gap.get("activeDays") == 2
                and rec_gap.get("activeDates") == [
                    hu.day_string(ref_day - dt.timedelta(days=200)),
                    hu.day_string(ref_day - dt.timedelta(days=20)),
                ],
                f"Tier 3 #7b: 180-day multi-day span fallback emits 2 boundary activeDays, not 181 (got {rec_gap.get('activeDays') if rec_gap else None}, {rec_gap.get('activeDates') if rec_gap else None})",
            )

        print("Tier 3 #8: DST 23h spring-forward and 25h fall-back span attribution (TZ=America/New_York)")
        dst_script = (
            "import datetime as dt, importlib.util, json, sys; "
            "spec = importlib.util.spec_from_file_location('hu', sys.argv[1]); "
            "hu = importlib.util.module_from_spec(spec); "
            "spec.loader.exec_module(hu); "
            "d_spring_prev = dt.date(2026, 3, 7); d_spring = dt.date(2026, 3, 8); "
            "s0 = hu.day_start_epoch(d_spring_prev); s1 = hu.day_start_epoch(d_spring); s2 = hu.day_start_epoch(dt.date(2026, 3, 9)); "
            "sp = hu._attribute_row_span_recent(s0, s2, d_spring_prev, d_spring, 4700, dt.date(2026, 3, 2), d_spring); "
            "d_fall_prev = dt.date(2026, 10, 31); d_fall = dt.date(2026, 11, 1); "
            "f0 = hu.day_start_epoch(d_fall_prev); f1 = hu.day_start_epoch(d_fall); f2 = hu.day_start_epoch(dt.date(2026, 11, 2)); "
            "fb = hu._attribute_row_span_recent(f0, f2, d_fall_prev, d_fall, 4900, dt.date(2026, 10, 26), d_fall); "
            "print(json.dumps({'spring_len': s2 - s1, 'spring': [(str(d), hu.round_scaled_tokens(v)) for d, v, _ in sp], "
            "'fall_len': f2 - f1, 'fall': [(str(d), hu.round_scaled_tokens(v)) for d, v, _ in fb]}))"
        )
        dst_out = json.loads(
            subprocess.check_output(
                [sys.executable, "-I", "-B", "-c", dst_script, str(COLLECTOR_PATH)],
                env={**os.environ, "TZ": "America/New_York"},
                text=True,
            )
        )
        expect(
            dst_out["spring_len"] == 23 * 3600
            and dst_out["spring"] == [["2026-03-07", 2400], ["2026-03-08", 2300]]
            and dst_out["fall_len"] == 25 * 3600
            and dst_out["fall"] == [["2026-10-31", 2400], ["2026-11-01", 2500]],
            f"Tier 3 #8: DST 23h (2400/2300) and 25h (2400/2500) exact wall-clock attribution ({dst_out})",
        )

        print("Tier 3 #9: multi-store aggregation merges tokens, reasoningTokens, cacheWrite, sessions, prompts, and stores counts")
        with tempfile.TemporaryDirectory() as td:
            c1 = sqlite3.connect(Path(td) / "state.db")
            c1.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c1.execute("INSERT INTO sessions VALUES ('p1_s1', ?)", (ref_ts,))
            c1.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c1.execute("INSERT INTO messages VALUES ('p1_s1', 'user', ?)", (ref_ts,))
            c1.execute(full_usage_ddl)
            c1.execute(
                "INSERT INTO session_model_usage VALUES ('p1_s1','shared-model','anthropic','',1000,500,100,40,200,0.05,NULL,'estimated',?,?,2,'coding')",
                (ref_ts, ref_ts),
            )
            c1.commit()
            c1.close()

            prof = Path(td) / "profiles" / "work"
            prof.mkdir(parents=True)
            c2 = sqlite3.connect(prof / "state.db")
            c2.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            c2.execute("INSERT INTO sessions VALUES ('p2_s1', ?)", (ref_ts - 86400,))
            c2.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c2.execute("INSERT INTO messages VALUES ('p2_s1', 'user', ?)", (ref_ts,))
            c2.execute(full_usage_ddl)
            c2.execute(
                "INSERT INTO session_model_usage VALUES ('p2_s1','shared-model','anthropic','',2000,300,50,60,150,0.07,0.06,'actual',?,?,3,'coding')",
                (ref_ts, ref_ts),
            )
            c2.commit()
            c2.close()

            os.environ["HERMES_HOME"] = td
            rec_multi = hu.build_record(now=ref_utc)
            expect(
                rec_multi is not None
                and rec_multi["details"]["stores"] == {"found": 2, "scanned": 2, "failed": 0}
                and rec_multi["totalSessions"] == 2
                and rec_multi["totalPrompts"] == 2
                and rec_multi["todayPrompts"] == 2
                and rec_multi["todayTotalTokens"] == 4050
                and rec_multi["activeDays"] == 2
                and rec_multi["modelUsage"]["shared-model"]["inputTokens"] == 3000
                and rec_multi["modelUsage"]["shared-model"]["outputTokens"] == 800
                and rec_multi["modelUsage"]["shared-model"]["cacheReadInputTokens"] == 150
                and rec_multi["modelUsage"]["shared-model"]["cacheCreationInputTokens"] == 100
                and rec_multi["modelUsage"]["shared-model"]["reasoningTokens"] == 350
                and rec_multi["details"]["totals"]["cacheWrite"] == 100
                and rec_multi["details"]["totals"]["reasoning"] == 350
                and rec_multi["details"]["totals"]["calls"] == 5
                and rec_multi["details"]["truncated"] is False,
                f"Tier 3 #9: multi-store aggregation merged all fields cleanly "
                f"(stores={rec_multi['details']['stores'] if rec_multi else None}, mu={rec_multi['modelUsage'] if rec_multi else None}, tot={rec_multi['details']['totals'] if rec_multi else None})",
            )

        # ------------------------------------------------------------------
        # Audit Regression Tests (#9.1 - #9.11 & --write CLI coverage)
        # ------------------------------------------------------------------
        print("Audit #9.1: indexed SQL window queries include positive-clock-skew rows in 23:55-23:59:59")
        skew_day = dt.date(2026, 6, 15)
        skew_today_start = hu.day_start_epoch(skew_day)
        skew_tomorrow_start = hu.day_start_epoch(skew_day + dt.timedelta(days=1))
        skew_now = skew_tomorrow_start - 120.0  # 23:58:00 local time
        skew_sec = skew_tomorrow_start + 60.0
        skew_exact = skew_now + hu.FUTURE_SKEW_TOLERANCE_SECONDS  # exact +300s boundary
        skew_ms = (skew_tomorrow_start + 120.0) * 1000.0
        skew_too_far = skew_now + hu.FUTURE_SKEW_TOLERANCE_SECONDS + 1.0

        # 9.1a: Numeric-indexed sessions + messages
        conn_sk1 = sqlite3.connect(":memory:", isolation_level=None)
        conn_sk1.row_factory = sqlite3.Row
        conn_sk1.execute("CREATE TABLE sessions (id TEXT, started_at REAL, ended_at REAL, last_activity_at REAL)")
        conn_sk1.execute("CREATE INDEX idx_s_start ON sessions(started_at)")
        conn_sk1.execute("CREATE INDEX idx_s_end ON sessions(ended_at)")
        conn_sk1.execute("CREATE INDEX idx_s_last ON sessions(last_activity_at)")
        conn_sk1.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
        conn_sk1.execute("CREATE INDEX idx_m_ts ON messages(timestamp)")
        conn_sk1.executemany(
            "INSERT INTO sessions VALUES (?, ?, ?, ?)",
            [
                ("s_sec", skew_sec, None, None),
                ("s_exact", None, skew_exact, None),
                ("s_ms", None, None, skew_ms),
                ("s_far", skew_too_far, None, None),
            ],
        )
        conn_sk1.executemany(
            "INSERT INTO messages VALUES (?, 'user', ?)",
            [
                ("m_sec", skew_sec),
                ("m_exact", skew_exact),
                ("m_ms", skew_ms),
                ("m_far", skew_too_far),
            ],
        )
        acc_sk1 = hu.Accumulator()
        hu.scan_store(conn_sk1, acc_sk1, today=skew_day, now_epoch=skew_now)
        conn_sk1.close()
        expect(
            acc_sk1.today_sessions == 6 and acc_sk1.today_prompts == 3,
            f"Audit #9.1a: numeric-indexed 23:58 skew matched 3 sessions + 3 messages (got sessions={acc_sk1.today_sessions}, prompts={acc_sk1.today_prompts})",
        )

        # 9.1b: TEXT-affinity indexed sessions + messages
        conn_sk2 = sqlite3.connect(":memory:", isolation_level=None)
        conn_sk2.row_factory = sqlite3.Row
        conn_sk2.execute("CREATE TABLE sessions (id TEXT, started_at TEXT)")
        conn_sk2.execute("CREATE INDEX idx_st_start ON sessions(started_at)")
        conn_sk2.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp TEXT)")
        conn_sk2.execute("CREATE INDEX idx_mt_ts ON messages(timestamp)")
        conn_sk2.executemany(
            "INSERT INTO sessions VALUES (?, ?)",
            [
                ("s_sec", str(skew_sec)),
                ("s_exact", str(int(skew_exact))),
                ("s_ms", str(int(skew_ms))),
                ("s_far", str(skew_too_far)),
            ],
        )
        conn_sk2.executemany(
            "INSERT INTO messages VALUES (?, 'user', ?)",
            [
                ("m_sec", str(skew_sec)),
                ("m_exact", str(int(skew_exact))),
                ("m_ms", str(int(skew_ms))),
                ("m_far", str(skew_too_far)),
            ],
        )
        acc_sk2 = hu.Accumulator()
        hu.scan_store(conn_sk2, acc_sk2, today=skew_day, now_epoch=skew_now)
        conn_sk2.close()
        expect(
            acc_sk2.today_sessions == 6 and acc_sk2.today_prompts == 3,
            f"Audit #9.1b: TEXT-indexed 23:58 skew matched 3 sessions + 3 messages (got sessions={acc_sk2.today_sessions}, prompts={acc_sk2.today_prompts})",
        )

        # 9.1c: Role+timestamp composite index without session_id column
        conn_sk3 = sqlite3.connect(":memory:", isolation_level=None)
        conn_sk3.row_factory = sqlite3.Row
        conn_sk3.execute("CREATE TABLE messages (role TEXT, timestamp REAL)")
        conn_sk3.execute("CREATE INDEX idx_m_rt ON messages(role, timestamp)")
        conn_sk3.executemany(
            "INSERT INTO messages VALUES ('user', ?)",
            [(skew_sec,), (skew_exact,), (skew_ms,), (skew_too_far,)],
        )
        acc_sk3 = hu.Accumulator()
        hu.scan_store(conn_sk3, acc_sk3, today=skew_day, now_epoch=skew_now)
        conn_sk3.close()
        expect(
            acc_sk3.today_prompts == 3,
            f"Audit #9.1c: role+timestamp indexed 23:58 skew matched 3 prompts (got {acc_sk3.today_prompts})",
        )

        print("Audit #9.2: commutative merge of observed-empty store and cost-only store never fabricates tokens: 0")
        def _run_empty_plus_cost_only(empty_first: bool) -> dict:
            with tempfile.TemporaryDirectory() as td:
                primary_path = Path(td) / "state.db"
                prof_dir = Path(td) / "profiles" / "work"
                prof_dir.mkdir(parents=True)
                profile_path = prof_dir / "state.db"
                empty_db, cost_db = (primary_path, profile_path) if empty_first else (profile_path, primary_path)
                ce = sqlite3.connect(empty_db)
                ce.execute(full_usage_ddl)
                ce.commit()
                ce.close()
                cc = sqlite3.connect(cost_db)
                cc.execute(full_usage_ddl)
                cc.execute(
                    "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',NULL,NULL,NULL,NULL,NULL,0.05,NULL,'estimated',?,?,1,'coding')",
                    (ref_ts, ref_ts),
                )
                cc.commit()
                cc.close()
                os.environ["HERMES_HOME"] = td
                return hu.build_record(now=ref_utc)

        rec_ec_1 = _run_empty_plus_cost_only(empty_first=True)
        rec_ec_2 = _run_empty_plus_cost_only(empty_first=False)
        expect(
            rec_ec_1["details"]["totals"]["rows"] == 1
            and rec_ec_1["details"]["totals"]["tokens"] is None
            and "partialTokens" not in rec_ec_1["details"]["totals"]
            and rec_ec_1["details"]["totals"] == rec_ec_2["details"]["totals"],
            f"Audit #9.2a: empty-then-cost-only and cost-only-then-empty produce identical tokens=None without partialTokens "
            f"(ord1={rec_ec_1['details']['totals']}, ord2={rec_ec_2['details']['totals']})",
        )
        b_empty = hu.new_detail_bucket()
        b_empty["tokens"] = 0
        b_miss = hu.new_detail_bucket()
        b_miss["rows"] = 1
        d1 = hu.new_detail_bucket()
        hu._merge_detail_bucket(d1, b_empty)
        hu._merge_detail_bucket(d1, b_miss)
        d2 = hu.new_detail_bucket()
        hu._merge_detail_bucket(d2, b_miss)
        hu._merge_detail_bucket(d2, b_empty)
        expect(
            d1 == d2 and d1["rows"] == 1 and d1["tokens"] is None and d1["partialTokens"] is False,
            f"Audit #9.2b: _merge_detail_bucket is strictly commutative on empty-sentinel + missing-only ({d1} vs {d2})",
        )

        print("Audit #9.3: pre-1970 local dates (epoch 0 west of UTC) rejected in _scan_usage_source")
        import textwrap as _textwrap
        tz_script = _textwrap.dedent("""
            import datetime as dt, importlib.util, json, os, sqlite3, sys, tempfile
            from pathlib import Path
            spec = importlib.util.spec_from_file_location('hu', sys.argv[1])
            hu = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(hu)
            ref_utc = dt.datetime(2026, 6, 15, 18, 0, tzinfo=dt.timezone.utc)
            ref_ts = ref_utc.timestamp()
            ddl = (
                'CREATE TABLE session_model_usage ('
                'session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT,'
                'input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,'
                'cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL,'
                'actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL,'
                'api_call_count INTEGER, task TEXT)'
            )
            out = {}
            with tempfile.TemporaryDirectory() as td:
                c = sqlite3.connect(Path(td) / 'state.db')
                c.execute(ddl)
                c.execute("INSERT INTO session_model_usage VALUES ('s0','m','nous','',100,50,0,0,0,0.01,NULL,'estimated',0,0,1,'coding')")
                c.commit()
                c.close()
                os.environ['HERMES_HOME'] = td
                r0 = hu.build_record(now=ref_utc)
                out['both_zero'] = {'activeDays': r0.get('activeDays'), 'activeDates': r0.get('activeDates'), 'truncated': r0['details']['truncated'], 'warnings': r0['details']['warnings']}
            with tempfile.TemporaryDirectory() as td:
                c = sqlite3.connect(Path(td) / 'state.db')
                c.execute(ddl)
                c.execute("INSERT INTO session_model_usage VALUES ('s1','m','nous','',100,50,0,0,0,0.01,NULL,'estimated',0,?,1,'coding')", (ref_ts,))
                c.commit()
                c.close()
                os.environ['HERMES_HOME'] = td
                r1 = hu.build_record(now=ref_utc)
                out['first_zero'] = {'activeDays': r1.get('activeDays'), 'activeDates': r1.get('activeDates'), 'truncated': r1['details']['truncated'], 'warnings': r1['details']['warnings']}
            with tempfile.TemporaryDirectory() as td:
                c = sqlite3.connect(Path(td) / 'state.db')
                c.execute(ddl)
                c.execute("INSERT INTO session_model_usage VALUES ('s2','m','nous','',100,50,0,0,0,0.01,NULL,'estimated',?,0,1,'coding')", (ref_ts,))
                c.commit()
                c.close()
                os.environ['HERMES_HOME'] = td
                r2 = hu.build_record(now=ref_utc)
                out['last_zero'] = {'activeDays': r2.get('activeDays'), 'activeDates': r2.get('activeDates'), 'truncated': r2['details']['truncated'], 'warnings': r2['details']['warnings']}
            print(json.dumps(out))
        """)
        tz_out = json.loads(
            subprocess.check_output(
                [sys.executable, "-I", "-B", "-c", tz_script, str(COLLECTOR_PATH)],
                env={**os.environ, "TZ": "America/Los_Angeles"},
                text=True,
            )
        )
        expect(
            tz_out["both_zero"]["activeDays"] == 0
            and tz_out["both_zero"]["activeDates"] == []
            and tz_out["both_zero"]["truncated"] is True
            and "invalid_timestamp" in tz_out["both_zero"]["warnings"],
            f"Audit #9.3a: epoch 0/0 under America/Los_Angeles rejected without 1969-12-31 ({tz_out['both_zero']})",
        )
        expect(
            tz_out["first_zero"]["activeDates"] == ["2026-06-15"]
            and "invalid_timestamp" in tz_out["first_zero"]["warnings"]
            and tz_out["last_zero"]["activeDates"] == ["2026-06-15"]
            and "invalid_timestamp" in tz_out["last_zero"]["warnings"],
            f"Audit #9.3b: mixed epoch-0 endpoints reject 1969-12-31 and preserve valid endpoint ({tz_out['first_zero']}, {tz_out['last_zero']})",
        )

        print("Audit #9.4: quota_io.directory(create=True) opens existing ancestors before calling os.mkdir")
        if not sandbox_blocks_root_openat:
            with tempfile.TemporaryDirectory(dir=quota_parent) as td:
                mkdir_calls: list[str] = []
                real_mkdir = os.mkdir

                def _spy_mkdir(path_arg, mode=0o777, *, dir_fd=None):
                    mkdir_calls.append(str(path_arg))
                    return real_mkdir(path_arg, mode, dir_fd=dir_fd)

                os.mkdir = _spy_mkdir
                try:
                    with qio.directory(Path(td) / "new_a" / "new_b", create=True):
                        pass
                finally:
                    os.mkdir = real_mkdir
                expect(
                    mkdir_calls == ["new_a", "new_b"],
                    f"Audit #9.4a: directory(create=True) called os.mkdir ONLY for missing components ({mkdir_calls})",
                )

                # Even if os.mkdir always raises EROFS, opening an existing directory with create=True succeeds.
                import errno as _errno_94

                def _rofs_mkdir(path_arg, mode=0o777, *, dir_fd=None):
                    raise OSError(_errno_94.EROFS, "Read-only file system", str(path_arg))

                os.mkdir = _rofs_mkdir
                rofs_ok = False
                try:
                    with qio.directory(Path(td) / "new_a" / "new_b", create=True):
                        rofs_ok = True
                finally:
                    os.mkdir = real_mkdir
                expect(
                    rofs_ok,
                    "Audit #9.4b: directory(existing_dir, create=True) succeeds when os.mkdir raises EROFS on ancestors",
                )

        print("Audit #9.5: store_paths() surfaces PermissionError and ELOOP as truncated + store_unreadable")
        # 9.5a: ELOOP symlink loop on state.db and profiles
        with tempfile.TemporaryDirectory() as td:
            p_loop = Path(td) / "state.db"
            p_alt = Path(td) / "loop_target.db"
            os.symlink(p_alt, p_loop)
            os.symlink(p_loop, p_alt)
            os.environ["HERMES_HOME"] = td
            acc_loop = hu.Accumulator()
            found_loop = hu.store_paths(acc_loop)
            expect(
                found_loop == []
                and acc_loop.truncated is True
                and "store_unreadable" in acc_loop.warnings,
                f"Audit #9.5a: ELOOP state.db sets truncated=True + store_unreadable (found={found_loop}, warnings={acc_loop.warnings})",
            )

        with tempfile.TemporaryDirectory() as td:
            prof_a = Path(td) / "profiles"
            prof_b = Path(td) / "profiles_loop"
            os.symlink(prof_b, prof_a)
            os.symlink(prof_a, prof_b)
            os.environ["HERMES_HOME"] = td
            acc_ploop = hu.Accumulator()
            found_ploop = hu.store_paths(acc_ploop)
            expect(
                found_ploop == []
                and acc_ploop.truncated is True
                and "store_unreadable" in acc_ploop.warnings,
                f"Audit #9.5b: ELOOP profiles dir sets truncated=True + store_unreadable (warnings={acc_ploop.warnings})",
            )

        # 9.5c: PermissionError on chmod 000 profile subdir & HERMES_HOME (non-root)
        if os.geteuid() != 0:
            with tempfile.TemporaryDirectory() as td:
                locked_prof = Path(td) / "profiles" / "locked"
                locked_prof.mkdir(parents=True)
                (locked_prof / "state.db").write_bytes(b"")
                os.chmod(locked_prof, 0o000)
                try:
                    os.environ["HERMES_HOME"] = td
                    acc_perm = hu.Accumulator()
                    found_perm = hu.store_paths(acc_perm)
                finally:
                    os.chmod(locked_prof, 0o700)
                expect(
                    found_perm == []
                    and acc_perm.truncated is True
                    and "store_unreadable" in acc_perm.warnings,
                    f"Audit #9.5c: chmod 000 profile dir sets truncated=True + store_unreadable (warnings={acc_perm.warnings})",
                )

            with tempfile.TemporaryDirectory() as td:
                locked_home = Path(td) / "hermes_locked"
                locked_home.mkdir()
                os.chmod(locked_home, 0o000)
                try:
                    os.environ["HERMES_HOME"] = str(locked_home)
                    rec_locked = hu.build_record(now=ref_utc)
                finally:
                    os.chmod(locked_home, 0o700)
                expect(
                    rec_locked is not None
                    and rec_locked["hasLocalStats"] is False
                    and rec_locked["details"]["truncated"] is True
                    and "store_unreadable" in rec_locked["details"]["warnings"],
                    f"Audit #9.5d: unreadable HERMES_HOME emits truncated store_unreadable record instead of None ({rec_locked['details'] if rec_locked else None})",
                )

        print("Audit #9.6: MAX_TRACKED_BUCKETS caps today_by_model/pending_undated_tokens and MAX_SESSION_IDS avoids buffering unadmitted sessions")
        orig_max_buckets = hu.MAX_TRACKED_BUCKETS
        orig_max_sessions = hu.MAX_SESSION_IDS
        try:
            hu.MAX_TRACKED_BUCKETS = 8
            hu.MAX_SESSION_IDS = 4
            cap_mid = hu.day_start_epoch(ref_day)
            cap_now = cap_mid + 12 * 3600.0  # local noon -> exact 12h/12h split in any timezone
            cap_yest = cap_mid - 12 * 3600.0
            conn_cap = make_memory_conn()
            # 20 distinct single-day today models -> must cap today_tokens_by_model at <= 9 (8 + 'other')
            for i in range(20):
                conn_cap.execute(
                    "INSERT INTO session_model_usage VALUES (?,?, 'nous','',100,0,0,0,0,0.01,NULL,'estimated',?,?,1,'coding')",
                    (f"s_single_{i}", f"model_{i:02d}", cap_now, cap_now),
                )
            # 10 distinct multi-day sessions overlapping today (only first 4 admitted to message_day_weights; rest take immediate span fallback)
            # plus 10 distinct undated sessions (all past cap -> immediate invalid_timestamp, not buffered)
            for i in range(10):
                sid = f"s_multi_{i}"
                conn_cap.execute(
                    "INSERT INTO session_model_usage VALUES (?,?, 'nous','',200,0,0,0,0,0.01,NULL,'estimated',?,?,1,'coding')",
                    (sid, f"model_{i:02d}", cap_yest, cap_now),
                )
                conn_cap.execute("INSERT INTO messages VALUES (?, 'assistant', ?)", (sid, cap_yest))
                conn_cap.execute("INSERT INTO messages VALUES (?, 'assistant', ?)", (sid, cap_now))
            for i in range(10):
                sid = f"s_undated_{i}"
                conn_cap.execute(
                    "INSERT INTO session_model_usage VALUES (?,?, 'nous','',50,0,0,0,0,0.01,NULL,'estimated',NULL,NULL,1,'coding')",
                    (sid, f"undated_model_{i:02d}"),
                )
                conn_cap.execute("INSERT INTO messages VALUES (?, 'assistant', ?)", (sid, cap_now))
            acc_cap = hu.Accumulator()
            hu.scan_store(conn_cap, acc_cap, today=ref_day, now_epoch=cap_now)
            conn_cap.close()
            expect(
                len(acc_cap.today_tokens_by_model) <= hu.MAX_TRACKED_BUCKETS + 1
                and set(acc_cap.today_tokens_by_model).issubset(set(acc_cap.tokens_by_model))
                and "other" in acc_cap.today_tokens_by_model
                and "model_buckets_folded" in acc_cap.warnings
                and "usage_rows_capped" in acc_cap.warnings
                and "invalid_timestamp" in acc_cap.warnings,
                f"Audit #9.6a: today_tokens_by_model capped ({len(acc_cap.today_tokens_by_model)} keys) and unadmitted sessions handled ({acc_cap.warnings})",
            )
            # Verify unadmitted multi-day sessions (6 sessions x 200 tokens split 12h/12h -> 600 today tokens) were NOT dropped
            today_toks_cap = hu.round_scaled_tokens(acc_cap.today_total_tokens_scaled)
            expect(
                today_toks_cap == 20 * 100 + 10 * 100,
                f"Audit #9.6b: span fallback preserved today tokens for capped multi-day sessions (got {today_toks_cap}, expected 3000)",
            )
        finally:
            hu.MAX_TRACKED_BUCKETS = orig_max_buckets
            hu.MAX_SESSION_IDS = orig_max_sessions

        print("Audit #9.7: quota_io.write_snapshot() persists the sanitized dict returned by validate()")
        with tempfile.TemporaryDirectory(dir=quota_parent) as td:
            now_97 = time.time()
            snap_mixed = make_snap(
                "openai-codex",
                fetchedAt=now_97,
                expiresAt=now_97 + qio.TTL,
                windows=[
                    {"label": "expired", "usedPercent": 90, "remainingPercent": 10, "resetAt": now_97 - 60},
                    {"label": "active", "usedPercent": 20, "remainingPercent": 80, "resetAt": now_97 + 3600},
                ],
                available=True,
                status="observed",
            )
            snap_all_expired = make_snap(
                "anthropic",
                fetchedAt=now_97,
                expiresAt=now_97 + qio.TTL,
                windows=[
                    {"label": "expired_only", "usedPercent": 95, "remainingPercent": 5, "resetAt": now_97 - 30},
                ],
                available=True,
                status="observed",
            )
            with _scoped_nofollow_directory(td):
                qio.write_snapshot(Path(td) / "q", "openai-codex", snap_mixed)
                qio.write_snapshot(Path(td) / "q", "anthropic", snap_all_expired)
            raw_mixed = json.loads((Path(td) / "q" / "openai-codex.json").read_text())
            raw_exp = json.loads((Path(td) / "q" / "anthropic.json").read_text())
            expect(
                len(raw_mixed["windows"]) == 1
                and raw_mixed["windows"][0]["label"] == "active"
                and raw_mixed["available"] is True
                and raw_mixed["status"] == "observed",
                f"Audit #9.7a: write_snapshot stripped expired window on disk ({raw_mixed['windows']})",
            )
            expect(
                raw_exp["windows"] == []
                and raw_exp["available"] is False
                and raw_exp["status"] == "unavailable",
                f"Audit #9.7b: write_snapshot recalculated available=False/status=unavailable on disk ({raw_exp})",
            )

        print("Audit #9.8: undated cost-only rows mark truncated + invalid_timestamp when unplaceable")
        # 9.8a: No messages table
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',NULL,NULL,NULL,NULL,NULL,0.05,NULL,'estimated',NULL,NULL,1,'coding')"
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_98a = hu.build_record(now=ref_utc)
            expect(
                rec_98a is not None
                and rec_98a["details"]["truncated"] is True
                and "invalid_timestamp" in rec_98a["details"]["warnings"],
                f"Audit #9.8a: undated cost-only row without messages table marks invalid_timestamp ({rec_98a['details'] if rec_98a else None})",
            )

        # 9.8b: Messages table present, but session has no assistant messages
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_missing','m1','nous','',NULL,NULL,NULL,NULL,NULL,0.05,NULL,'estimated',NULL,NULL,1,'coding')"
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_98b = hu.build_record(now=ref_utc)
            expect(
                rec_98b is not None
                and rec_98b["details"]["truncated"] is True
                and "invalid_timestamp" in rec_98b["details"]["warnings"],
                f"Audit #9.8b: undated cost-only row with no assistant messages marks invalid_timestamp ({rec_98b['details'] if rec_98b else None})",
            )

        # 9.8c: Messages table present and session HAS assistant message today -> placed without invalid_timestamp
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.execute("INSERT INTO messages VALUES ('s_ok', 'assistant', ?)", (ref_ts,))
            c.execute(full_usage_ddl)
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_ok','m1','nous','',NULL,NULL,NULL,NULL,NULL,0.05,NULL,'estimated',NULL,NULL,1,'coding')"
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_98c = hu.build_record(now=ref_utc)
            expect(
                rec_98c is not None
                and "invalid_timestamp" not in rec_98c["details"]["warnings"]
                and rec_98c["recentDays"][-1]["messageCount"] is None,
                f"Audit #9.8c: undated cost-only row placed via assistant message has no invalid_timestamp ({rec_98c['details'] if rec_98c else None})",
            )

        print("Audit #9.9: serialize_record() does not mutate caller dict or invent activeDates, and stdout main() logs ValueError")
        orig_rec_99 = {
            "schemaVersion": 1,
            "id": "hermes",
            "name": "Hermes Agent",
            "modelUsage": {
                f"model-{'z' * 80}-{i:03d}": {
                    "inputTokens": 10,
                    "outputTokens": 5,
                    "cacheReadInputTokens": 0,
                    "cacheCreationInputTokens": 0,
                    "reasoningTokens": 0,
                }
                for i in range(1500)
            },
            "details": {"truncated": False, "warnings": []},
        }
        orig_rec_99_snapshot = json.loads(json.dumps(orig_rec_99))
        ser_99 = json.loads(hu.serialize_record(orig_rec_99))
        expect(
            orig_rec_99 == orig_rec_99_snapshot
            and "activeDates" not in orig_rec_99
            and "activeDates" not in ser_99
            and ser_99["details"]["truncated"] is True
            and "payload_truncated" in ser_99["details"]["warnings"],
            "Audit #9.9a: serialize_record did not mutate input record and did not synthesize activeDates",
        )

        # Verify stdout main() logs ValueError to stderr when record exceeds MAX_RECORD_BYTES even after stage-2
        import io as _io
        orig_build_99 = hu.build_record
        orig_stderr_99 = sys.stderr
        orig_stdout_99 = sys.stdout
        buf_err_99 = _io.StringIO()
        buf_out_99 = _io.StringIO()
        try:
            hu.build_record = lambda **kw: {
                "schemaVersion": 1,
                "id": "hermes",
                "huge": "x" * (hu.MAX_RECORD_BYTES + 1024),
                "details": {"truncated": False, "warnings": []},
            }
            sys.stderr = buf_err_99
            sys.stdout = buf_out_99
            rc_99 = hu.main([])
        finally:
            hu.build_record = orig_build_99
            sys.stderr = orig_stderr_99
            sys.stdout = orig_stdout_99
        expect(
            rc_99 == 1 and "payload ceiling" in buf_err_99.getvalue() and buf_out_99.getvalue() == "",
            f"Audit #9.9b: stdout main() logged ValueError to stderr and exited 1 (rc={rc_99}, stderr={buf_err_99.getvalue().strip()!r})",
        )

        print("Audit #9.10: quota_io rejects NUL/empty names with OSError and closes fd if os.fdopen raises")
        nul_dir_err = None
        try:
            with qio.directory("/tmp/bad\x00dir"):
                pass
        except Exception as exc:
            nul_dir_err = exc
        empty_dir_err = None
        try:
            with qio.directory(""):
                pass
        except Exception as exc:
            empty_dir_err = exc
        nul_name_err = None
        try:
            qio.atomic_write(quota_parent, "bad\x00.json", b"{}")
        except Exception as exc:
            nul_name_err = exc
        empty_name_err = None
        try:
            qio.atomic_write(quota_parent, "", b"{}")
        except Exception as exc:
            empty_name_err = exc
        expect(
            isinstance(nul_dir_err, OSError)
            and isinstance(empty_dir_err, OSError)
            and isinstance(nul_name_err, OSError)
            and isinstance(empty_name_err, OSError),
            f"Audit #9.10a: NUL/empty path & filename raise OSError ({type(nul_dir_err)}, {type(empty_dir_err)}, {type(nul_name_err)}, {type(empty_name_err)})",
        )

        with tempfile.TemporaryDirectory(dir=quota_parent) as td:
            opened_fds: list[int] = []
            real_open = os.open
            real_fdopen = os.fdopen

            def _track_open(path_arg, flags_arg, mode_arg=0o777, *, dir_fd=None):
                fd_val = real_open(path_arg, flags_arg, mode_arg, dir_fd=dir_fd)
                if str(path_arg).startswith(".quota-"):
                    opened_fds.append(fd_val)
                return fd_val

            def _fail_fdopen(fd_arg, *args, **kwargs):
                raise RuntimeError("injected fdopen failure")

            os.open = _track_open
            os.fdopen = _fail_fdopen
            fdopen_raised = False
            try:
                with _scoped_nofollow_directory(td):
                    qio.atomic_write(td, "leak_test.json", b"hello")
            except RuntimeError:
                fdopen_raised = True
            finally:
                os.open = real_open
                os.fdopen = real_fdopen

            fd_closed = False
            if opened_fds:
                try:
                    os.fstat(opened_fds[0])
                except OSError as exc:
                    import errno as _errno_910
                    fd_closed = exc.errno == _errno_910.EBADF
            expect(
                fdopen_raised and len(opened_fds) == 1 and fd_closed and list(Path(td).iterdir()) == [],
                f"Audit #9.10b: fdopen failure closed fd (closed={fd_closed}) and cleaned temp file ({list(Path(td).iterdir())})",
            )

        print("Audit #9.11: scan_store() skips remaining optional SQL queries after sqlite_budget_exceeded")
        conn_911 = make_memory_conn()
        conn_911.execute("INSERT INTO sessions VALUES ('s1', ?, NULL, NULL)", (ref_ts,))
        conn_911.execute("INSERT INTO messages VALUES ('s1', 'user', ?)", (ref_ts,))
        conn_911.execute(
            "INSERT INTO session_model_usage VALUES ('s1','m1','nous','',100,50,0,0,0,0.01,NULL,'estimated',?,?,1,'coding')",
            (ref_ts, ref_ts),
        )
        traced_911: list[str] = []
        conn_911.set_trace_callback(traced_911.append)
        # Trip budget as soon as sessions COUNT(*) executes
        trip_911 = {"hit": False}

        def _budget_911() -> int:
            if trip_911["hit"]:
                return 1
            if any("FROM sessions" in q for q in traced_911):
                trip_911["hit"] = True
                return 1
            return 0

        conn_911.set_progress_handler(_budget_911, 1)
        buf_err_911 = _io.StringIO()
        orig_stderr_911 = sys.stderr
        sys.stderr = buf_err_911
        try:
            acc_911 = hu.Accumulator()
            ok_911 = hu.scan_store(conn_911, acc_911, today=ref_day, now_epoch=ref_ts)
        finally:
            sys.stderr = orig_stderr_911
            conn_911.close()
        ran_messages_after = any("FROM messages" in q for q in traced_911)
        stderr_lines_911 = [ln for ln in buf_err_911.getvalue().splitlines() if ln.strip()]
        expect(
            ok_911 is True
            and "sqlite_budget_exceeded" in acc_911.warnings
            and not ran_messages_after
            and len(stderr_lines_911) == 1,
            f"Audit #9.11: skipped messages queries after sqlite_budget_exceeded (ran_msg={ran_messages_after}, stderr_lines={len(stderr_lines_911)}, warnings={acc_911.warnings})",
        )

        print("Audit #6: CLI --write mode writes 0o600 JSON atomically and handles error paths")
        with tempfile.TemporaryDirectory(dir=quota_parent) as td_w:
            home_w = Path(td_w) / "hermes"
            state_w = Path(td_w) / "state"
            home_w.mkdir()
            state_w.mkdir()
            cw = sqlite3.connect(home_w / "state.db")
            cw.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
            cw.execute("INSERT INTO sessions VALUES ('s1', ?)", (time.time(),))
            cw.execute(full_usage_ddl)
            cw.execute(
                "INSERT INTO session_model_usage VALUES ('s1','gpt-5','openai-codex','',500,250,0,0,50,0.02,NULL,'estimated',?,?,2,'coding')",
                (time.time(), time.time()),
            )
            cw.commit()
            cw.close()

            proc_w = subprocess.run(
                [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--write"],
                env={**os.environ, "HERMES_HOME": str(home_w), "XDG_STATE_HOME": str(state_w)},
                capture_output=True,
                text=True,
            )
            out_json_path = state_w / "omarchy" / "agents" / "usage" / "hermes.json"
            written_ok = False
            mode_ok = False
            if proc_w.returncode == 0 and out_json_path.is_file():
                written = json.loads(out_json_path.read_text())
                written_ok = (
                    written.get("hasLocalStats") is True
                    and written.get("totalSessions") == 1
                    and written.get("details", {}).get("totals", {}).get("tokens") == 750
                )
                mode_ok = (os.stat(out_json_path).st_mode & 0o777) == 0o600
            expect(
                proc_w.returncode == 0
                and proc_w.stdout == ""
                and "wrote" in proc_w.stderr
                and written_ok
                and mode_ok,
                f"Audit #6a: CLI --write wrote 0o600 hermes.json cleanly (rc={proc_w.returncode}, stderr={proc_w.stderr.strip()!r}, written_ok={written_ok}, mode_ok={mode_ok})",
            )

            # --write --limits-only
            state_w_lim = Path(td_w) / "state_lim"
            state_w_lim.mkdir()
            proc_wl = subprocess.run(
                [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--write", "--limits-only"],
                env={**os.environ, "HERMES_HOME": str(home_w), "XDG_STATE_HOME": str(state_w_lim)},
                capture_output=True,
                text=True,
            )
            out_lim_path = state_w_lim / "omarchy" / "agents" / "usage" / "hermes.json"
            lim_written_ok = (
                proc_wl.returncode == 0
                and out_lim_path.is_file()
                and json.loads(out_lim_path.read_text()).get("hasLocalStats") is False
            )
            expect(
                lim_written_ok,
                f"Audit #6b: CLI --write --limits-only wrote quota-only hermes.json (rc={proc_wl.returncode}, stderr={proc_wl.stderr.strip()!r})",
            )

            # --write error path: symlinked XDG_STATE_HOME rejected by quota_io.directory(O_NOFOLLOW)
            sym_state = Path(td_w) / "sym_state"
            os.symlink(state_w, sym_state)
            proc_w_err = subprocess.run(
                [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--write"],
                env={**os.environ, "HERMES_HOME": str(home_w), "XDG_STATE_HOME": str(sym_state)},
                capture_output=True,
                text=True,
            )
            expect(
                proc_w_err.returncode == 1 and "hermes-usage:" in proc_w_err.stderr,
                f"Audit #6c: CLI --write rejected symlinked XDG_STATE_HOME with exit 1 + stderr (rc={proc_w_err.returncode}, stderr={proc_w_err.stderr.strip()!r})",
            )

        # ------------------------------------------------------------------
        # Local Monitoring Accuracy Upgrades & --checkpoint-db Regression Suite
        # ------------------------------------------------------------------
        print("Accuracy #1: 23:59 -> 00:01 midnight-crossing session uses observed assistant message day (no boundary cliff-fall)")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
            c.execute(full_usage_ddl)
            mid_ts = hu.day_start_epoch(ref_day)
            t_2359 = mid_ts - 60.0   # yesterday 23:59:00
            t_0001 = mid_ts + 60.0   # today 00:01:00
            now_0005 = dt.datetime.fromtimestamp(mid_ts + 300.0, tz=dt.timezone.utc)
            # User started session at 23:59, assistant replied at 00:01
            c.execute("INSERT INTO messages VALUES ('s_mid', 'user', ?)", (t_2359,))
            c.execute("INSERT INTO messages VALUES ('s_mid', 'assistant', ?)", (t_0001,))
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_mid','m1','nous','',1000,0,0,0,0,0.01,NULL,'estimated',?,?,1,'ordinary')",
                (t_2359, t_0001),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_mid = hu.build_record(now=now_0005)
            yest_str = hu.day_string(ref_day - dt.timedelta(days=1))
            yest_bar = [d for d in rec_mid["recentDays"] if d["date"] == yest_str][0]
            expect(
                rec_mid is not None
                and rec_mid.get("todayTotalTokens") == 1000
                and yest_bar["messageCount"] == 0
                and rec_mid["details"]["dailyAttribution"] == "estimated from assistant-message activity or row times",
                f"Accuracy #1: 23:59->00:01 session attributed 100% to reply day (today={rec_mid.get('todayTotalTokens') if rec_mid else None}, yest={yest_bar['messageCount']})",
            )

        print("Accuracy #2: span fallback within 7d window does NOT inflate activeDays / activeDates across idle gaps")
        for label_2, with_empty_messages in (("inlined span (no messages table)", False), ("_apply_span_fallback (0 msgs in range)", True)):
            with tempfile.TemporaryDirectory() as td:
                c = sqlite3.connect(Path(td) / "state.db")
                if with_empty_messages:
                    c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)")
                c.execute(full_usage_ddl)
                d_start = ref_day - dt.timedelta(days=4)
                t_start = hu.day_start_epoch(d_start) + 43200.0
                t_end = hu.day_start_epoch(ref_day) + 43200.0
                now_d = dt.datetime.fromtimestamp(t_end + 3600.0, tz=dt.timezone.utc)
                c.execute(
                    "INSERT INTO session_model_usage VALUES ('s_idle','m1','nous','',4000,0,0,0,0,0.04,NULL,'estimated',?,?,2,'ordinary')",
                    (t_start, t_end),
                )
                c.commit()
                c.close()
                os.environ["HERMES_HOME"] = td
                rec_idle = hu.build_record(now=now_d)
                recent_nonzero = [d["date"] for d in rec_idle["recentDays"] if (d.get("messageCount") or 0) > 0]
                expect(
                    rec_idle is not None
                    and len(recent_nonzero) == 5
                    and rec_idle.get("activeDays") == 2
                    and rec_idle.get("activeDates") == [hu.day_string(d_start), hu.day_string(ref_day)],
                    f"Accuracy #2 ({label_2}): 5-day 7d span yields activeDays=2 endpoints only, not 5 "
                    f"(activeDays={rec_idle.get('activeDays') if rec_idle else None}, activeDates={rec_idle.get('activeDates') if rec_idle else None}, recent_nonzero={len(recent_nonzero)})",
                )

        print("Accuracy #3: model-aware message_day_weights isolates per-model days and falls back to session-wide when messages.model is absent/empty")
        with tempfile.TemporaryDirectory() as td:
            c = sqlite3.connect(Path(td) / "state.db")
            c.execute("CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL, model TEXT)")
            c.execute(full_usage_ddl)
            d1_ts = hu.day_start_epoch(ref_day - dt.timedelta(days=1)) + 43200.0
            d2_ts = hu.day_start_epoch(ref_day) + 43200.0
            now_m = dt.datetime.fromtimestamp(d2_ts + 3600.0, tz=dt.timezone.utc)
            # Day 1: 3 msgs for model-a + 1 NULL-model msg (total 4 session msgs on Day 1)
            for i in range(3):
                c.execute("INSERT INTO messages VALUES ('s_mm', 'assistant', ?, 'model-a')", (d1_ts + i,))
            c.execute("INSERT INTO messages VALUES ('s_mm', 'assistant', ?, NULL)", (d1_ts + 10,))
            # Day 2: 2 msgs for model-b + 1 empty-string-model msg (total 3 session msgs on Day 2)
            for i in range(2):
                c.execute("INSERT INTO messages VALUES ('s_mm', 'assistant', ?, 'model-b')", (d2_ts + i,))
            c.execute("INSERT INTO messages VALUES ('s_mm', 'assistant', ?, '')", (d2_ts + 10,))
            # All 3 models span [Day 1, Day 2]
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_mm','model-a','nous','',1000,0,0,0,0,0.01,NULL,'estimated',?,?,3,'ordinary')",
                (d1_ts, d2_ts),
            )
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_mm','model-b','nous','',2000,0,0,0,0,0.02,NULL,'estimated',?,?,2,'ordinary')",
                (d1_ts, d2_ts),
            )
            c.execute(
                "INSERT INTO session_model_usage VALUES ('s_mm','model-c','nous','',1400,0,0,0,0,0.01,NULL,'estimated',?,?,2,'ordinary')",
                (d1_ts, d2_ts),
            )
            c.commit()
            c.close()
            os.environ["HERMES_HOME"] = td
            rec_mm = hu.build_record(now=now_m)
            yest_str = hu.day_string(ref_day - dt.timedelta(days=1))
            yest_bar = [d for d in rec_mm["recentDays"] if d["date"] == yest_str][0]
            # model-a: 100% Day 1 (1000, 0)
            # model-b: 100% Day 2 (0, 2000)
            # model-c: session-wide 4/7 Day 1 (800), 3/7 Day 2 (600)
            expect(
                rec_mm is not None
                and rec_mm.get("todayTotalTokens") == 2600
                and yest_bar["messageCount"] == 1800
                and rec_mm.get("todayTokensByModel") == {"model-b": 2000, "model-c": 600},
                f"Accuracy #3: model-aware message weights prevented cross-model bleed and fell back for unlabelled model-c "
                f"(today={rec_mm.get('todayTotalTokens') if rec_mm else None}, yest={yest_bar['messageCount']}, tbm={rec_mm.get('todayTokensByModel') if rec_mm else None})",
            )

        print("Accuracy #4: MAX_PROFILE_ENTRIES ignores non-directory files and caps real profile dirs deterministically after sorting")
        orig_max_prof = hu.MAX_PROFILE_ENTRIES
        try:
            hu.MAX_PROFILE_ENTRIES = 3
            with tempfile.TemporaryDirectory() as td:
                pdir = Path(td) / "profiles"
                pdir.mkdir()
                # Create 20 non-directory files that would previously evict real profiles!
                for i in range(20):
                    (pdir / f"00_stray_file_{i:02d}.txt").write_text("not a dir")
                for pname in ("z_p1", "z_p2", "z_p3"):
                    d = pdir / pname
                    d.mkdir()
                    c = sqlite3.connect(d / "state.db")
                    c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
                    c.commit()
                    c.close()
                os.environ["HERMES_HOME"] = td
                acc_p1 = hu.Accumulator()
                found_p1 = hu.store_paths(acc_p1)
                expect(
                    len(found_p1) == 3 and acc_p1.truncated is False,
                    f"Accuracy #4a: 20 non-dir files did not evict 3 real profile dirs (found={len(found_p1)}, trunc={acc_p1.truncated})",
                )
                # Add a 4th real profile dir lexicographically first -> deterministic sort keeps a_p0, z_p1, z_p2 and caps z_p3
                d0 = pdir / "a_p0"
                d0.mkdir()
                c = sqlite3.connect(d0 / "state.db")
                c.execute("CREATE TABLE sessions (id TEXT, started_at REAL)")
                c.commit()
                c.close()
                acc_p2 = hu.Accumulator()
                found_p2 = hu.store_paths(acc_p2)
                found_names = [p.parent.name for p in found_p2]
                expect(
                    found_names == ["a_p0", "z_p1", "z_p2"]
                    and acc_p2.truncated is True
                    and "store_unreadable" in acc_p2.warnings,
                    f"Accuracy #4b: >MAX_PROFILE_ENTRIES real dirs sorted deterministically before cap (names={found_names}, trunc={acc_p2.truncated})",
                )
        finally:
            hu.MAX_PROFILE_ENTRIES = orig_max_prof

        print("Accuracy #5: --checkpoint-db baseline safety, 0o600 perms, multi-day exact deltas, mixed remainder, reset, pruning, --limits-only skip, & fail-safe fallback")
        with tempfile.TemporaryDirectory(dir=quota_parent) as td_cp:
            with _scoped_nofollow_directory(td_cp):
                home_cp = Path(td_cp) / "hermes"
                home_cp.mkdir()
                cp_path = Path(td_cp) / "app-support" / "delta-checkpoints.sqlite3"

                day0 = ref_day - dt.timedelta(days=3)
                day1 = ref_day - dt.timedelta(days=2)
                day4 = ref_day
                t_past_start = hu.day_start_epoch(day0 - dt.timedelta(days=3)) + 3600.0
                t_past_end = hu.day_start_epoch(day0 - dt.timedelta(days=2)) + 3600.0
                t_hist_d_prev = hu.day_start_epoch(day0 - dt.timedelta(days=1)) + 43200.0
                t_day0_noon = hu.day_start_epoch(day0) + 43200.0
                now_day0 = dt.datetime.fromtimestamp(t_day0_noon + 3600.0, tz=dt.timezone.utc)

                c = sqlite3.connect(home_cp / "state.db")
                c.execute(full_usage_ddl)
                # Pre-existing historical rows before checkpointing starts
                c.execute(
                    "INSERT INTO session_model_usage VALUES ('s_past','m_old','nous','',5000,0,0,0,0,0.05,NULL,'estimated',?,?,5,'ordinary')",
                    (t_past_start, t_past_end),
                )
                c.execute(
                    "INSERT INTO session_model_usage VALUES ('s_hist_multi','m_hist','nous','',1000,0,0,0,0,0.01,NULL,'estimated',?,?,2,'ordinary')",
                    (t_hist_d_prev, t_day0_noon),
                )
                c.commit()
                c.close()

                os.environ["HERMES_HOME"] = str(home_cp)

                # 5a: First-seen baseline ONLY (no historical dump into today's deltas) + 0o600 permissions + WAL
                rec_cp0 = hu.build_record(now=now_day0, checkpoint_db=cp_path)
                cp_mode = os.stat(cp_path).st_mode & 0o777
                cp_conn = sqlite3.connect(cp_path)
                n_baselines_0 = cp_conn.execute("SELECT COUNT(*) FROM row_baselines").fetchone()[0]
                n_deltas_0 = cp_conn.execute("SELECT COUNT(*) FROM daily_deltas").fetchone()[0]
                journal_mode = str(cp_conn.execute("PRAGMA journal_mode").fetchone()[0]).lower()
                cp_conn.close()
                expect(
                    rec_cp0 is not None
                    and cp_mode == 0o600
                    and journal_mode == "wal"
                    and n_baselines_0 == 2
                    and n_deltas_0 == 0
                    and rec_cp0.get("todayTotalTokens") == 500
                    and rec_cp0["details"]["dailyAttribution"] == "estimated from assistant-message activity or row times",
                    f"Accuracy #5a: first-seen baseline recorded without historical dump into today "
                    f"(mode={oct(cp_mode)}, wal={journal_mode}, baselines={n_baselines_0}, deltas={n_deltas_0}, today={rec_cp0.get('todayTotalTokens') if rec_cp0 else None})",
                )

                # 5b: Mixed checkpoint + offline-remainder attribution on s_hist_multi (+400 live delta on day0)
                c = sqlite3.connect(home_cp / "state.db")
                c.execute(
                    "UPDATE session_model_usage SET input_tokens = 1400, api_call_count = 3 WHERE session_id = 's_hist_multi'"
                )
                c.commit()
                c.close()
                rec_cp_mix = hu.build_record(now=now_day0, checkpoint_db=cp_path)
                prev_day_str = hu.day_string(day0 - dt.timedelta(days=1))
                prev_bar = [d for d in rec_cp_mix["recentDays"] if d["date"] == prev_day_str][0]
                # Exact +400 delta on day0 + 50/50 span fallback on 1000 offline remainder -> day0=900, prev_day=500
                expect(
                    rec_cp_mix is not None
                    and rec_cp_mix.get("todayTotalTokens") == 900
                    and prev_bar["messageCount"] == 500
                    and rec_cp_mix["details"]["dailyAttribution"] == "local_delta_checkpoints_with_fallback",
                    f"Accuracy #5b: mixed checkpoint (+400 exact) + offline remainder (1000 -> 500/500) attributed accurately "
                    f"(today={rec_cp_mix.get('todayTotalTokens') if rec_cp_mix else None}, prev={prev_bar['messageCount']}, attr={rec_cp_mix['details']['dailyAttribution'] if rec_cp_mix else None})",
                )

                # 5c: Multi-day exact delta attribution across simulated days with idle gap (Day 1 -> Day 4)
                # Use a fresh store + checkpoint DB so all overlapping multi-day rows are 100% covered by checkpoints.
                home_exact = Path(td_cp) / "hermes_exact"
                home_exact.mkdir()
                cp_exact = Path(td_cp) / "app-support" / "exact-checkpoints.sqlite3"
                t_d1 = hu.day_start_epoch(day1) + 36000.0
                now_d1 = dt.datetime.fromtimestamp(t_d1 + 60.0, tz=dt.timezone.utc)
                t_d4 = hu.day_start_epoch(day4) + 36000.0
                now_d4 = dt.datetime.fromtimestamp(t_d4 + 60.0, tz=dt.timezone.utc)

                c = sqlite3.connect(home_exact / "state.db")
                c.execute(full_usage_ddl)
                c.execute(
                    "INSERT INTO session_model_usage VALUES ('s_live','claude-sonnet','anthropic','',700,300,0,0,0,0.01,NULL,'estimated',?,?,1,'coding')",
                    (t_d1, t_d1),
                )
                c.commit()
                c.close()
                os.environ["HERMES_HOME"] = str(home_exact)
                hu.build_record(now=now_d1, checkpoint_db=cp_exact)
                # Second burst on Day 1 (+500 -> total 1500)
                c = sqlite3.connect(home_exact / "state.db")
                c.execute(
                    "UPDATE session_model_usage SET input_tokens = 1100, output_tokens = 400, api_call_count = 2, last_seen = ? WHERE session_id = 's_live'",
                    (t_d1 + 30.0,),
                )
                c.commit()
                c.close()
                hu.build_record(now=now_d1, checkpoint_db=cp_exact)
                # Idle on Day 2 & Day 3, then resumed on Day 4 (+300 -> total 1800)
                c = sqlite3.connect(home_exact / "state.db")
                c.execute(
                    "UPDATE session_model_usage SET input_tokens = 1300, output_tokens = 500, api_call_count = 3, last_seen = ? WHERE session_id = 's_live'",
                    (t_d4,),
                )
                c.commit()
                c.close()
                rec_exact = hu.build_record(now=now_d4, checkpoint_db=cp_exact)
                # Run a second time with unchanged counters to verify idempotency (no double-counting)
                rec_exact_2 = hu.build_record(now=now_d4, checkpoint_db=cp_exact)
                day_bars = {d["date"]: d["messageCount"] for d in rec_exact["recentDays"]}
                expect(
                    rec_exact is not None
                    and rec_exact.get("todayTotalTokens") == 300
                    and rec_exact.get("todayTokensByModel") == {"claude-sonnet": 300}
                    and day_bars.get(hu.day_string(day1)) == 1500
                    and day_bars.get(hu.day_string(day1 + dt.timedelta(days=1))) == 0
                    and day_bars.get(hu.day_string(day4)) == 300
                    and rec_exact.get("activeDays") == 2
                    and rec_exact.get("activeDates") == [hu.day_string(day1), hu.day_string(day4)]
                    and rec_exact["details"]["dailyAttribution"] == "local_delta_checkpoints"
                    and rec_exact_2.get("todayTotalTokens") == 300
                    and {d["date"]: d["messageCount"] for d in rec_exact_2["recentDays"]} == day_bars,
                    f"Accuracy #5c: multi-day exact checkpoint attribution across idle gap + idempotency "
                    f"(today={rec_exact.get('todayTotalTokens') if rec_exact else None}, bars={day_bars}, active={rec_exact.get('activeDates') if rec_exact else None}, attr={rec_exact['details']['dailyAttribution'] if rec_exact else None})",
                )

                # 5d: Counter-reset safety (compacted/rebuilt counter < baseline purges stale deltas cleanly)
                c = sqlite3.connect(home_exact / "state.db")
                c.execute(
                    "UPDATE session_model_usage SET input_tokens = 200, output_tokens = 0, api_call_count = 1 WHERE session_id = 's_live'"
                )
                c.commit()
                c.close()
                rec_reset = hu.build_record(now=now_d4, checkpoint_db=cp_exact)
                cp_conn = sqlite3.connect(cp_exact)
                reset_deltas = cp_conn.execute(
                    "SELECT COUNT(*) FROM daily_deltas WHERE session_id = 's_live'"
                ).fetchone()[0]
                reset_base_total = cp_conn.execute(
                    "SELECT total_tokens FROM row_baselines WHERE session_id = 's_live'"
                ).fetchone()[0]
                cp_conn.close()
                expect(
                    rec_reset is not None
                    and reset_deltas == 0
                    and reset_base_total == 200
                    and rec_reset["details"]["dailyAttribution"] == "estimated from assistant-message activity or row times",
                    f"Accuracy #5d: counter decrease reset baseline to 200 and purged stale daily_deltas (deltas={reset_deltas}, base={reset_base_total})",
                )

                # 5e: Pruning of daily_deltas older than CHECKPOINT_RETENTION_DAYS (~35 days)
                old_prune_day = hu.day_string(day4 - dt.timedelta(days=40))
                cp_conn = sqlite3.connect(cp_exact)
                cp_conn.execute(
                    "INSERT INTO daily_deltas VALUES ('old_store','s_old','m','ordinary',?,100,100,0,0,0,0,1,0.0,0.0,?)",
                    (old_prune_day, t_d4 - 86400 * 40),
                )
                cp_conn.commit()
                cp_conn.close()
                c = sqlite3.connect(home_exact / "state.db")
                c.execute(
                    "UPDATE session_model_usage SET input_tokens = 300, api_call_count = 2 WHERE session_id = 's_live'"
                )
                c.commit()
                c.close()
                hu.build_record(now=now_d4, checkpoint_db=cp_exact)
                cp_conn = sqlite3.connect(cp_exact)
                stale_left = cp_conn.execute(
                    "SELECT COUNT(*) FROM daily_deltas WHERE day = ?", (old_prune_day,)
                ).fetchone()[0]
                fresh_delta = cp_conn.execute(
                    "SELECT total_tokens FROM daily_deltas WHERE session_id = 's_live' AND day = ?",
                    (hu.day_string(day4),),
                ).fetchone()
                cp_conn.close()
                expect(
                    stale_left == 0 and fresh_delta is not None and fresh_delta[0] == 100,
                    f"Accuracy #5e: >35d daily_deltas pruned while fresh +100 delta kept (stale_left={stale_left}, fresh={fresh_delta})",
                )

            # 5f: CLI --limits-only skips checkpoint DB completely (does not create parent dir or DB file)
            limits_cp = Path(td_cp) / "should_not_exist" / "cp.sqlite3"
            proc_lim_cp = subprocess.run(
                [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--limits-only", "--checkpoint-db", str(limits_cp)],
                env={**os.environ, "HERMES_HOME": str(home_exact)},
                capture_output=True,
                text=True,
            )
            lim_rec = json.loads(proc_lim_cp.stdout) if proc_lim_cp.returncode == 0 and proc_lim_cp.stdout else None
            expect(
                proc_lim_cp.returncode == 0
                and lim_rec is not None
                and lim_rec.get("hasLocalStats") is False
                and lim_rec["details"]["dailyAttribution"] == "skipped (--limits-only)"
                and not limits_cp.exists()
                and not limits_cp.parent.exists(),
                f"Accuracy #5f: --limits-only skipped --checkpoint-db completely (rc={proc_lim_cp.returncode}, exists={limits_cp.exists()})",
            )

            # 5g: Fail-safe fallback on symlinked file, symlinked parent dir, corrupt DB, and unwritable (0400) DB
            real_target = Path(td_cp) / "real_target.sqlite3"
            real_target.write_bytes(b"")
            sym_file = Path(td_cp) / "sym_cp.sqlite3"
            os.symlink(real_target, sym_file)

            sym_parent = Path(td_cp) / "sym_dir"
            os.symlink(Path(td_cp) / "app-support", sym_parent)

            corrupt_cp = Path(td_cp) / "corrupt.sqlite3"
            corrupt_cp.write_bytes(b"NOT A SQLITE DATABASE" * 16)
            os.chmod(corrupt_cp, 0o600)

            ro_cp = Path(td_cp) / "readonly.sqlite3"
            ro_cp.write_bytes(b"")
            os.chmod(ro_cp, 0o400)

            fail_cases = [
                ("symlinked file", sym_file),
                ("symlinked parent", sym_parent / "cp.sqlite3"),
                ("corrupt file", corrupt_cp),
            ]
            if os.geteuid() != 0:
                fail_cases.append(("unwritable 0400 file", ro_cp))

            try:
                for fc_label, fc_path in fail_cases:
                    proc_fc = subprocess.run(
                        [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--checkpoint-db", str(fc_path)],
                        env={**os.environ, "HERMES_HOME": str(home_exact)},
                        capture_output=True,
                        text=True,
                    )
                    fc_rec = json.loads(proc_fc.stdout) if proc_fc.returncode == 0 and proc_fc.stdout else None
                    expect(
                        proc_fc.returncode == 0
                        and fc_rec is not None
                        and fc_rec.get("hasLocalStats") is True
                        and fc_rec["details"]["totals"]["tokens"] == 300
                        and "checkpoint db" in proc_fc.stderr,
                        f"Accuracy #5g ({fc_label}): failed safe to read-only collection with exit 0 + stderr note "
                        f"(rc={proc_fc.returncode}, stderr={proc_fc.stderr.strip()!r})",
                    )
            finally:
                try:
                    os.chmod(ro_cp, 0o600)
                except OSError:
                    pass

            # 5h: CLI end-to-end --checkpoint-db succeeds cleanly and keeps 0o600 permissions
            cli_cp = Path(td_cp) / "cli-support" / "cli.sqlite3"
            proc_cli_cp = subprocess.run(
                [sys.executable, "-I", "-B", str(COLLECTOR_PATH), "--checkpoint-db", str(cli_cp)],
                env={**os.environ, "HERMES_HOME": str(home_exact)},
                capture_output=True,
                text=True,
            )
            cli_rec = json.loads(proc_cli_cp.stdout) if proc_cli_cp.returncode == 0 and proc_cli_cp.stdout else None
            expect(
                proc_cli_cp.returncode == 0
                and proc_cli_cp.stderr == ""
                and cli_rec is not None
                and cli_rec.get("hasLocalStats") is True
                and cli_cp.is_file()
                and (os.stat(cli_cp).st_mode & 0o777) == 0o600,
                f"Accuracy #5h: CLI --checkpoint-db created 0o600 DB cleanly with empty stderr (rc={proc_cli_cp.returncode}, stderr={proc_cli_cp.stderr!r})",
            )

    finally:
        if orig_home is None:
            os.environ.pop("HERMES_HOME", None)
        else:
            os.environ["HERMES_HOME"] = orig_home

    print("")
    print(f"{passes} passed, {failures} failed")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    raise SystemExit(run_all())
