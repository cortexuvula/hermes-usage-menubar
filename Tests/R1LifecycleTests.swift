// XCTest-free lifecycle test driver for R1/I2 (compiled only for tests, never
// into the app). Uses the real PythonCollectorExecutor against synthetic python
// scripts and the repository-owned collector.
import Foundation

var failures = 0
var passes = 0
var tempDirs: [String] = []

func expect(_ cond: Bool, _ label: String) {
    if cond { passes += 1; print("  ✓ \(label)") }
    else { failures += 1; print("  ✗ FAIL: \(label)") }
}

func writeScript(_ body: String) -> String {
    let dir = NSTemporaryDirectory() + "/hermes-r1-\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    tempDirs.append(dir)
    let p = dir + "/collector.py"
    try? body.write(toFile: p, atomically: true, encoding: .utf8)
    return p
}

func cleanupTempDirs() {
    for dir in tempDirs {
        try? FileManager.default.removeItem(atPath: dir)
    }
}

@main
struct R1Tests {
    static func main() {
        defer { cleanupTempDirs() }

        print("R1: oversized stdout (2 MiB, 32x pipe capacity)")
        do {
            let script = writeScript("""
            import sys
            sys.stdout.write('{"pad":"' + 'A' * (2*1024*1024) + '"}')
            sys.stdout.flush()
            """)
            let start = Date()
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 15, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            let elapsed = Date().timeIntervalSince(start)
            if case .failure(let msg) = out.kind {
                expect(msg.contains("exceeded"), "classified as oversized: \(msg.prefix(80))")
            } else { expect(false, "expected failure for oversized output") }
            expect(elapsed < 15, "completed without deadlock (took \(String(format: "%.2f", elapsed))s)")
        }

        print("R1: heavy stderr (512 KiB) + normal stdout")
        do {
            let script = writeScript("""
            import sys
            sys.stderr.write('E' * (512*1024))
            sys.stderr.flush()
            sys.stdout.write('{"ok":true}')
            """)
            let start = Date()
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 15, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            let elapsed = Date().timeIntervalSince(start)
            if case .success(let data) = out.kind {
                expect(String(data: data, encoding: .utf8) == "{\"ok\":true}", "stdout intact")
            } else { expect(false, "expected success despite heavy stderr") }
            expect(elapsed < 15, "no stderr deadlock (took \(String(format: "%.2f", elapsed))s)")
        }

        print("R1: child never exits (sleep forever)")
        do {
            let script = writeScript("""
            import time
            print('{"started":true}', flush=True)
            while True:
                time.sleep(1)
            """)
            let start = Date()
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 2, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            let elapsed = Date().timeIntervalSince(start)
            if case .failure(let msg) = out.kind {
                expect(msg.contains("timed out"), "timeout surfaced: \(msg)")
            } else { expect(false, "expected timeout failure") }
            expect(elapsed < 8, "terminated promptly (took \(String(format: "%.2f", elapsed))s)")
        }

        print("R1: oversized stdout AND never exits — worst case")
        do {
            let script = writeScript("""
            import sys, time
            while True:
                sys.stdout.write('B' * 65536)
                sys.stdout.flush()
            """)
            let start = Date()
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 2, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            let elapsed = Date().timeIntervalSince(start)
            if case .failure(let msg) = out.kind {
                expect(msg.contains("timed out"), "worst case still times out: \(msg)")
            } else { expect(false, "expected timeout in worst case") }
            expect(elapsed < 8, "no deadlock in worst case (took \(String(format: "%.2f", elapsed))s)")
        }

        print("R1/#11: child exits quickly while helper holds pipe open past deadline")
        do {
            let script = writeScript("""
            import subprocess, sys
            sys.stdout.write('{}')
            sys.stdout.flush()
            # Background grandchild inherits stdout pipe and holds it open for 4s
            subprocess.Popen(['/bin/sleep', '4'])
            """)
            let start = Date()
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 1.0, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            let elapsed = Date().timeIntervalSince(start)
            if case .failure(let msg) = out.kind {
                expect(msg.contains("timed out"), "pipe-held drain past deadline fails as timeout: \(msg)")
            } else {
                expect(false, "expected timeout failure when pipe stays open past deadline, got \(out.kind)")
            }
            expect(elapsed < 2.5, "bounded by single monotonic deadline (took \(String(format: "%.2f", elapsed))s)")
            expect(out.elapsed >= 0.9, "reported elapsed reflects total drain wait (\(String(format: "%.2f", out.elapsed))s)")
        }

        print("R1/#48: isolated Python ignores inherited PYTHONHOME/PYTHONPATH")
        do {
            let env = sanitizedCollectorEnvironment([
                "PYTHONHOME": "/var/empty",
                "PYTHONPATH": "/nonexistent",
                "VIRTUAL_ENV": "/nonexistent/venv",
                "HERMES_HOME": "/tmp/preserved-hermes",
                "HOME": "/Users/example",
            ])
            expect(env["PYTHONHOME"] == nil && env["PYTHONPATH"] == nil && env["VIRTUAL_ENV"] == nil,
                   "sanitizedCollectorEnvironment strips PYTHON* and VIRTUAL_ENV")
            expect(env["HERMES_HOME"] == "/tmp/preserved-hermes" && env["HOME"] == "/Users/example",
                   "sanitizedCollectorEnvironment preserves HERMES_HOME and HOME")

            // End-to-end subprocess check with PYTHONHOME set in parent environment
            let prevPythonHome = getenv("PYTHONHOME").map { String(cString: $0) }
            setenv("PYTHONHOME", "/var/empty", 1)
            defer {
                if let prev = prevPythonHome { setenv("PYTHONHOME", prev, 1) }
                else { unsetenv("PYTHONHOME") }
            }
            let script = writeScript("import sys; print('{\"isolated\":true}')")
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 5, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let data) = out.kind {
                expect(String(data: data, encoding: .utf8)?.contains("isolated") == true,
                       "collector runs cleanly despite inherited PYTHONHOME=/var/empty")
            } else {
                expect(false, "expected success under isolated Python despite PYTHONHOME=/var/empty, got \(out.kind)")
            }
        }

        print("R1: normal quick exit")
        do {
            let script = writeScript("""
            print('{"todayTotalTokens": 123}')
            """)
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 10, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let data) = out.kind {
                expect(String(data: data, encoding: .utf8)?.contains("123") == true, "payload captured")
            } else { expect(false, "expected success") }
        }

        print("R1: nonzero exit with stderr message")
        do {
            let script = writeScript("""
            import sys
            print('boom', file=sys.stderr)
            sys.exit(3)
            """)
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 10, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .failure(let msg) = out.kind {
                expect(msg.contains("exit 3") && msg.contains("boom"), "exit code + stderr surfaced: \(msg)")
            } else { expect(false, "expected exit failure") }
        }

        print("R1: subsequent executor usable after each case (no leaked state)")
        do {
            let script = writeScript("print('{}')")
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 5, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let d) = out.kind {
                expect(String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "{}", "fresh run after adversarial runs still succeeds")
            } else { expect(false, "expected success on fresh run") }
        }

        // t_8b4c98d0 + #4 + #10 + #23: repository-owned collector key space
        // unification, post-truncation trim canonicalization, and safe path encoding.
        print("t_8b4c98d0/#10: collector details.providers key space == providerUsage (L/R33/U/trailing-space)")
        do {
            let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            let collectorPath = repoRoot.appendingPathComponent("collector/hermes-usage.py").path
            expect(FileManager.default.fileExists(atPath: collectorPath),
                   "repository-owned collector present at \(collectorPath)")
            // #23: encode path as base64 UTF-8 bytes so quotes/special chars in checkout paths are safe data.
            let collectorPathB64 = Data(collectorPath.utf8).base64EncodedString()

            func collectorRecord(withGhost: Bool) -> UsageRecord? {
                let script = writeScript("""
                import base64, os, runpy, shutil, sqlite3, sys, tempfile, time
                home = tempfile.mkdtemp(prefix="hu-r1-t8b4c98d0-")
                try:
                    conn = sqlite3.connect(os.path.join(home, "state.db"))
                    conn.execute("CREATE TABLE session_model_usage (session_id TEXT, model TEXT, billing_provider TEXT, billing_mode TEXT, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL, actual_cost_usd REAL, cost_status TEXT, first_seen REAL, last_seen REAL, api_call_count INTEGER, task TEXT)")
                    now = time.time()
                    rows = [
                        ("sL", "", 100, 1.23, "estimated"),
                        ("sTrim", "a" * 31 + " suffix", 200, 0.50, "estimated"),
                    ]
                    rows += [("sr" + str(i), "p" + str(i).zfill(2), 10000 - i * 100, 0.10, "estimated") for i in range(1, 41)]
                    include_ghost = \(withGhost ? "True" : "False")
                    if include_ghost:
                        rows += [("sU", "ghost", 500, None, "unknown")]
                    for sid, bp, inp, est, status in rows:
                        conn.execute("INSERT INTO session_model_usage VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                                     (sid, "m", bp, "", inp, 100, 0, 0, 0, est, None, status, now - 7200, now, 1, None))
                    conn.commit(); conn.close()
                    os.environ["HERMES_HOME"] = home
                    sys.argv = ["hermes-usage.py", "--force"]
                    collector_path = base64.b64decode("\(collectorPathB64)").decode("utf-8")
                    runpy.run_path(collector_path, run_name="__main__")
                finally:
                    shutil.rmtree(home, ignore_errors=True)
                """)
                let out = PythonCollectorExecutor(scriptPath: script)
                    .run(timeout: 30, maxOutputBytes: CollectorRunner.maxOutputBytes,
                         maxErrorBytes: CollectorRunner.maxErrorBytes)
                guard case .success(let data) = out.kind else { return nil }
                return try? JSONDecoder().decode(UsageRecord.self, from: data)
            }

            let trimmedKey = String(repeating: "a", count: 31)

            // Mixed store: L + post-truncation-space + R33 + genuine-unknown ghost.
            if let rec = collectorRecord(withGhost: true) {
                let pu = Set((rec.providerUsage ?? [:]).keys)
                let det = rec.details?.providers ?? [:]
                expect(rec.details?.providerKeySpace == "canonical",
                       "collector emits providerKeySpace='canonical'")
                expect(rec.accountingDate != nil,
                       "collector emits accountingDate")
                expect(pu == Set(det.keys),
                       "details.providers keys == providerUsage keys (\(det.count) buckets)")
                expect(det["local"] != nil && det["unknown"] == nil,
                       "blank billing_provider keys 'local' in details, not 'unknown'")
                expect(det[trimmedKey] != nil && pu.contains(trimmedKey),
                       "#10: 'a'*31 + ' suffix' canonicalizes to identical trimmed key in both maps")
                expect(abs((resolveProviderCost(rec: rec, providerName: trimmedKey, legacyCost: 0.50) ?? -1) - 0.50) < 0.005,
                       "#10: post-truncation trimmed provider resolves real cost 0.50")
                expect(det["other"] == nil, "no 'other' collapse below the 64 cap")
                expect(abs((det["local"]?.estimatedUsd ?? -1) - 1.23) < 0.005,
                       "L: local detail cost 1.23, got \(det["local"]?.estimatedUsd ?? -1)")
                expect(abs((det["p40"]?.estimatedUsd ?? -1) - 0.10) < 0.005,
                       "R33: rank-40 provider present with real cost, got \(det["p40"]?.estimatedUsd ?? -1)")
                expect(det["ghost"]?.estimatedUsd == nil,
                       "U: genuine-unknown provider keeps estimatedUsd nil")
                expect(abs((resolveProviderCost(rec: rec, providerName: "local", legacyCost: 1.23) ?? -1) - 1.23) < 0.005,
                       "app fold: local row resolves its real cost (was —)")
                expect(abs((resolveProviderCost(rec: rec, providerName: "p40", legacyCost: 0.10) ?? -1) - 0.10) < 0.005,
                       "app fold: rank-40 row resolves its real cost (was —)")
                expect(hasNilProviderCost(rec), "mixed store still qualifies (ghost is genuinely unknown)")
                expect(totalsCostChipText(rec).hasPrefix("≥ "), "mixed store chip qualified")
                let lsr = rec.details?.totals?.latestStatusRows
                expect(lsr?["unknown"] == 1, "latestStatusRows unchanged: 1 unknown row, got \(lsr?["unknown"] ?? -1)")
            } else { expect(false, "mixed-store collector run produced no decodable record") }

            // Clean store: L + post-truncation-space + R33 only — every contributor's cost known.
            if let rec = collectorRecord(withGhost: false) {
                expect(!hasNilProviderCost(rec),
                       "clean store: no nil-cost provider — false qualification gone")
                expect(totalsCostChipText(rec) == "$5.73",
                       "clean store chip unqualified $5.73, got \(totalsCostChipText(rec))")
            } else { expect(false, "clean-store collector run produced no decodable record") }
        }

        print("Tier 2: end-to-end subprocess JSON contract (warnings, stores, saturated, actualUsd, lossy accounts)")
        do {
            let script = writeScript("""
            import json, time
            now = int(time.time())
            payload = {
                "id": "hermes",
                "name": "Hermes Agent",
                "schemaVersion": 1,
                "hasLocalStats": True,
                "todayTotalTokens": None,
                "providerUsage": {
                    "openrouter": {
                        "tokens": 42000,
                        "estimatedCostUsd": None,
                        "actualCostUsd": 0.85,
                    }
                },
                "details": {
                    "providerKeySpace": "canonical",
                    "truncated": True,
                    "saturated": True,
                    "warnings": ["store_unreadable", "counter_saturated", "missing_optional_tokens"],
                    "stores": {"found": 2, "scanned": 1, "failed": 1},
                    "totals": {"tokens": None, "calls": 3, "estimatedUsd": None, "actualUsd": 0.85},
                    "providers": {
                        "openrouter": {"tokens": 42000, "estimatedUsd": None, "actualUsd": 0.85}
                    },
                },
                "accounts": [
                    {"schemaVersion": 1, "provider": "broken", "plan": None},
                    {
                        "schemaVersion": 1,
                        "provider": "nous",
                        "scope": "account",
                        "accountSelection": "auto",
                        "fetchedAt": now - 30,
                        "expiresAt": now + 570,
                        "source": "hermes-account-usage",
                        "plan": "Pro",
                        "windows": [],
                        "available": True,
                        "status": "observed",
                        "accessStatus": "allowed",
                        "remainingUsd": 9.25,
                        "currency": "USD",
                    },
                ],
            }
            print(json.dumps(payload))
            """)
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 10, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let data) = out.kind,
               let rec = try? JSONDecoder().decode(UsageRecord.self, from: data) {
                let summary = classifyCollectionWarnings(rec)
                expect(rec.details?.stores == StoreCounts(found: 2, scanned: 1, failed: 1),
                       "R1 Tier 2: stores counts decoded over subprocess pipe")
                expect(summary.isPartialCollection && summary.isSaturated,
                       "R1 Tier 2: partial collection + saturation classified")
                expect(summary.bannerText?.contains("1 of 2 stores unreadable") == true,
                       "R1 Tier 2: banner surfaces failed store count")
                let orCost = resolveProviderCostBreakdown(rec: rec, providerName: "openrouter", usage: rec.providerUsage!["openrouter"]!)
                expect(orCost.estimatedUsd == nil && orCost.actualUsd == 0.85,
                       "R1 Tier 2: actualUsd resolved alongside nil estimatedUsd")
                expect(rec.accounts?.count == 1 && rec.accounts?.first?.provider == "nous" && rec.skippedAccountCount == 1,
                       "R1 Tier 2: lossy account decode kept valid Nous and skipped 1 malformed entry")
            } else {
                expect(false, "R1 Tier 2: subprocess payload failed to run or decode")
            }
        }

        print("Tier 3: end-to-end subprocess JSON contract (reasoningTokens, cacheWrite, subscriptionTokens, B-band, colliding models, openrouter USD, limits-only)")
        do {
            let script = writeScript("""
            import json, time
            now = int(time.time())
            payload = {
                "id": "hermes",
                "name": "Hermes Agent",
                "schemaVersion": 1,
                "updatedAt": "2026-10-20T21:00:00Z",
                "accountingDate": "2026-10-20",
                "hasLocalStats": True,
                "todayTotalTokens": 1250000000,
                "todayTokensPartial": True,
                "recentDays": [
                    {"date": "2026-10-18", "messageCount": 0},
                    {"date": "2026-10-19", "messageCount": None},
                    {"date": "2026-10-20", "messageCount": 1250000000, "partial": True},
                ],
                "activeDays": 10,
                "totalSessions": 25,
                "totalPrompts": 300,
                "modelUsage": {
                    "anthropic/claude-sonnet-4": {
                        "inputTokens": 400000000,
                        "outputTokens": 100000000,
                        "cacheReadInputTokens": 600000000,
                        "cacheCreationInputTokens": 100000000,
                        "reasoningTokens": 50000000,
                    },
                    "openrouter/claude-sonnet-4": {
                        "inputTokens": 20000000,
                        "outputTokens": 10000000,
                        "cacheReadInputTokens": 10000000,
                        "cacheCreationInputTokens": 10000000,
                        "reasoningTokens": 5000000,
                    },
                    "other": {
                        "inputTokens": 999999999,
                        "outputTokens": 0,
                        "cacheReadInputTokens": 0,
                        "cacheCreationInputTokens": 0,
                    },
                },
                "providerUsage": {
                    "anthropic": {"tokens": 1200000000, "subscriptionTokens": 900000000, "estimatedCostUsd": 0.0},
                    "nous": {"tokens": 0, "subscriptionTokens": 0, "estimatedCostUsd": 0.0},
                    "local": {"tokens": None, "subscriptionTokens": 0, "estimatedCostUsd": None},
                },
                "details": {
                    "providerKeySpace": "canonical",
                    "truncated": False,
                    "totals": {
                        "tokens": 1250000000,
                        "partialTokens": True,
                        "calls": 400,
                        "unknownCallRows": 0,
                        "reasoning": 55000000,
                        "cacheRead": 610000000,
                        "cacheWrite": 110000000,
                        "estimatedUsd": 0.0,
                    },
                },
                "accounts": [
                    {
                        "schemaVersion": 1,
                        "provider": "openrouter",
                        "scope": "account",
                        "accountSelection": "auto",
                        "fetchedAt": now - 15,
                        "expiresAt": now + 585,
                        "source": "openrouter",
                        "plan": "Pay-as-you-go",
                        "windows": [],
                        "available": True,
                        "status": "observed",
                        "accessStatus": "unknown",
                        "remainingUsd": 22.50,
                        "currency": "USD",
                    }
                ],
            }
            print(json.dumps(payload))
            """)
            let out = PythonCollectorExecutor(scriptPath: script)
                .run(timeout: 10, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let data) = out.kind,
               let rec = try? JSONDecoder().decode(UsageRecord.self, from: data) {
                expect(rec.modelUsage?["anthropic/claude-sonnet-4"]?.reasoningTokens == 50_000_000,
                       "R1 Tier 3: modelUsage.reasoningTokens decoded over pipe")
                expect(rec.details?.totals?.cacheWrite == 110_000_000,
                       "R1 Tier 3: details.totals.cacheWrite decoded over pipe")
                expect(todayTokensCellDisplay(rec).value == "≥ 1.2B",
                       "R1 Tier 3: B-band partial floor renders '≥ 1.2B', got '\(todayTokensCellDisplay(rec).value)'")
                let cache = aggregateCacheSummary(rec)
                expect(cache?.cacheRead == 610_000_000 && cache?.cacheWrite == 110_000_000,
                       "R1 Tier 3: aggregateCacheSummary decodes cacheRead + cacheWrite")
                let sub = aggregateSubscriptionSplit(rec)
                expect(sub?.subscriptionTokens == 900_000_000,
                       "R1 Tier 3: aggregateSubscriptionSplit sums provider subscriptionTokens")
                let models = sortedModelEntries(rec)
                expect(models.last?.0 == "other", "R1 Tier 3: sortedModelEntries pins 'other' last")
                let labels = disambiguatedModelNames(models.map(\.0))
                expect(labels["anthropic/claude-sonnet-4"] == "anthropic/claude-sonnet-4"
                       && labels["openrouter/claude-sonnet-4"] == "openrouter/claude-sonnet-4",
                       "R1 Tier 3: colliding shortNames preserved with provider prefixes")
                let provs = sortedProviderEntries(rec)
                expect(provs.map(\.0) == ["anthropic", "nous", "local"],
                       "R1 Tier 3: providers sorted positive -> 0 -> nil")
                let week = weekSummary(days: rec.recentDays ?? [])
                expect(week?.observedDays == 2 && week?.missingDays == 1,
                       "R1 Tier 3: weekSummary separates 0, nil, and partial days")
                let receipt = formatUsageReceipt(rec, loadState: .success, launchScope: .appDefaultRoot)
                expect(receipt.contains("Total reasoning: 55,000,000 tokens (aggregate)")
                       && receipt.contains("110,000,000 cache-write tokens")
                       && receipt.contains("Activity: 10 active days"),
                       "R1 Tier 3: receipt includes reasoning, cacheWrite, and activeDays")
                expect(rec.accounts?.first?.provider == "openrouter" && rec.accounts?.first?.remainingUsd == 22.50,
                       "R1 Tier 3: openrouter USD credit account decoded cleanly")
            } else {
                expect(false, "R1 Tier 3: subprocess payload failed to run or decode")
            }

            // Limits-only style quota payload (hasLocalStats: false + openrouter USD credit)
            let limitsScript = writeScript("""
            import json, time
            now = int(time.time())
            payload = {
                "id": "hermes",
                "name": "Hermes Agent",
                "schemaVersion": 1,
                "updatedAt": "2026-10-20T21:00:00Z",
                "hasLocalStats": False,
                "accounts": [
                    {
                        "schemaVersion": 1,
                        "provider": "openrouter",
                        "scope": "account",
                        "accountSelection": "auto",
                        "fetchedAt": now - 10,
                        "expiresAt": now + 590,
                        "source": "openrouter",
                        "plan": "Credits",
                        "windows": [],
                        "available": True,
                        "status": "observed",
                        "accessStatus": "unknown",
                        "remainingUsd": 5.25,
                        "currency": "USD",
                    }
                ],
                "details": {"truncated": False, "warnings": [], "scope": "device", "coverage": "account limits only"},
            }
            print(json.dumps(payload))
            """)
            let limitsOut = PythonCollectorExecutor(scriptPath: limitsScript)
                .run(timeout: 10, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let data) = limitsOut.kind,
               let rec = try? JSONDecoder().decode(UsageRecord.self, from: data) {
                expect(rec.hasLocalStats == false && rec.accounts?.count == 1 && rec.accounts?.first?.remainingUsd == 5.25,
                       "R1 Tier 3: --limits-only style quota-only payload decodes cleanly")
                expect(shouldShowAccountsSection(loadState: .noData, record: rec, accounts: rec.accounts ?? []),
                       "R1 Tier 3: --limits-only quota-only payload routes to accountsSection")
            } else {
                expect(false, "R1 Tier 3: limits-only subprocess payload failed to run or decode")
            }
        }

        print("R1/#8.14: uncaught signal termination distinguished from normal exit status")
        do {
            let sigScript = writeScript("""
            import os, signal
            os.kill(os.getpid(), signal.SIGKILL)
            """)
            let out = PythonCollectorExecutor(scriptPath: sigScript)
                .run(timeout: 10, maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .failure(let msg) = out.kind {
                expect(msg.contains("signal 9") && !msg.contains("exit 9"),
                       "R1/#8.14: SIGKILL classified as signal 9, not exit 9: \(msg)")
            } else {
                expect(false, "R1/#8.14: expected failure on SIGKILL, got \(out.kind)")
            }
        }

        print("R1/Realtime: PythonCollectorExecutor passes --checkpoint-db on full runs and omits it on --limits-only")
        do {
            let argStub = writeScript("""
            import json, sys
            print(json.dumps({"argv": sys.argv[1:]}))
            """)
            let dbURL = URL(fileURLWithPath: "/tmp/test-hermes-checkpoints.sqlite3")

            // 1. Full run without checkpointDBURL
            let fullNoDB = PythonCollectorExecutor(scriptPath: argStub)
                .run(mode: .full, timeout: 5,
                     maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let data) = fullNoDB.kind,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let argv = obj["argv"] as? [String] {
                expect(argv == ["--force"], "full without checkpointDB passes ['--force'], got \(argv)")
            } else {
                expect(false, "full without checkpointDB failed: \(fullNoDB.kind)")
            }

            // 2. Full run WITH checkpointDBURL
            let fullWithDB = PythonCollectorExecutor(scriptPath: argStub, checkpointDBURL: dbURL)
                .run(mode: .full, timeout: 5,
                     maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let data) = fullWithDB.kind,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let argv = obj["argv"] as? [String] {
                expect(argv == ["--force", "--checkpoint-db", dbURL.path],
                       "full with checkpointDB passes ['--force', '--checkpoint-db', path], got \(argv)")
            } else {
                expect(false, "full with checkpointDB failed: \(fullWithDB.kind)")
            }

            // 3. Limits-only run WITH checkpointDBURL must NEVER pass --checkpoint-db or --force
            let limitsWithDB = PythonCollectorExecutor(scriptPath: argStub, checkpointDBURL: dbURL)
                .run(mode: .limitsOnly, timeout: 5,
                     maxOutputBytes: CollectorRunner.maxOutputBytes,
                     maxErrorBytes: CollectorRunner.maxErrorBytes)
            if case .success(let data) = limitsWithDB.kind,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let argv = obj["argv"] as? [String] {
                expect(argv == ["--limits-only"],
                       "limitsOnly omits --checkpoint-db and --force, got \(argv)")
            } else {
                expect(false, "limitsOnly with checkpointDB failed: \(limitsWithDB.kind)")
            }

            // 4. UsageModel.defaultCollectorExecutor() wires strictly local Application Support checkpoint path
            let fakeResources = URL(fileURLWithPath: "/tmp/fake-resources", isDirectory: true)
            let defaultExec = UsageModel.defaultCollectorExecutor(resourceURL: fakeResources)
            if let pyExec = defaultExec as? PythonCollectorExecutor {
                expect(pyExec.checkpointDBURL?.path.hasSuffix("/Library/Application Support/ca.andrehugo.hermes-usage/delta-checkpoints.sqlite3") == true,
                       "UsageModel.defaultCollectorExecutor() wires delta-checkpoints.sqlite3 path, got '\(pyExec.checkpointDBURL?.path ?? "nil")'")
            } else {
                expect(false, "UsageModel.defaultCollectorExecutor() should return PythonCollectorExecutor")
            }
        }

        print("R1/Realtime: FSEventsHermesWatcher detects usage-export and WAL writes and stops cleanly")
        do {
            let watchRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("hermes-fsevents-\(UUID().uuidString)", isDirectory: true)
            let exportDir = watchRoot.appendingPathComponent("usage-export", isDirectory: true)
            let profileDir = watchRoot.appendingPathComponent("profiles/work", isDirectory: true)
            try? FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
            tempDirs.append(watchRoot.path)

            final class EventRecorder: @unchecked Sendable {
                private let lock = NSLock()
                private var events: [HermesFileEventKind] = []
                let exportSem = DispatchSemaphore(value: 0)
                let storeSem = DispatchSemaphore(value: 0)

                func record(_ kind: HermesFileEventKind) {
                    lock.lock()
                    events.append(kind)
                    lock.unlock()
                    switch kind {
                    case .usageExportOnly: exportSem.signal()
                    case .localStore: storeSem.signal()
                    }
                }

                func snapshot() -> [HermesFileEventKind] {
                    lock.lock()
                    defer { lock.unlock() }
                    return events
                }
            }

            let recorder = EventRecorder()
            let watcher = FSEventsHermesWatcher(hermesHome: watchRoot, latency: 0.05)
            watcher.start { kind in
                recorder.record(kind)
            }
            // Give FSEventStream a moment to register with the kernel
            Thread.sleep(forTimeInterval: 0.15)

            // Write quota export file atomically → .usageExportOnly
            let tmpQuota = exportDir.appendingPathComponent("anthropic.json.tmp")
            let dstQuota = exportDir.appendingPathComponent("anthropic.json")
            try? Data("{\"ok\":true}".utf8).write(to: tmpQuota)
            try? FileManager.default.moveItem(at: tmpQuota, to: dstQuota)
            let gotExport = recorder.exportSem.wait(timeout: .now() + 3.0) == .success
            expect(gotExport, "FSEventsHermesWatcher detected usage-export/ write as .usageExportOnly")

            // Write WAL file → .localStore
            let walURL = watchRoot.appendingPathComponent("state.db-wal")
            try? Data("wal-frame".utf8).write(to: walURL)
            let gotStore = recorder.storeSem.wait(timeout: .now() + 3.0) == .success
            expect(gotStore, "FSEventsHermesWatcher detected state.db-wal write as .localStore")

            // Stop cleanly — subsequent writes must NOT deliver events
            watcher.stop()
            let countAfterStop = recorder.snapshot().count
            let profileWal = profileDir.appendingPathComponent("state.db-wal")
            try? Data("post-stop".utf8).write(to: profileWal)
            Thread.sleep(forTimeInterval: 0.25)
            expect(recorder.snapshot().count == countAfterStop,
                   "FSEventsHermesWatcher delivers no events after stop() (before=\(countAfterStop), after=\(recorder.snapshot().count))")
        }

        print("")
        print("\(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
