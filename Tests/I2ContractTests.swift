// I2: contract + lifecycle test suite. Compiled with the library portion of
// the app (HermesUsage.swift, WITHOUT the @main file) — never into the app.
// Drives UsageModel through a synthetic CollectorExecuting and feeds fixture
// JSON, covering: malformed JSON, incompatible schema, missing-vs-zero,
// profile aggregation shape, stale retention, large outputs (via executor
// integration), and the R1/R2/R3/R6/R7 lifecycle semantics.
import Foundation
import SwiftUI

private final class TestCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var _passes = 0
    private var _failures = 0

    func record(_ cond: Bool) {
        lock.lock()
        if cond { _passes += 1 } else { _failures += 1 }
        lock.unlock()
    }

    func snapshot() -> (passes: Int, failures: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (_passes, _failures)
    }
}

private let counters = TestCounters()

func expect(_ cond: Bool, _ label: String) {
    counters.record(cond)
    if cond { print("  ✓ \(label)") }
    else { print("  ✗ FAIL: \(label)") }
}

/// Scripted executor: returns queued outcomes in order.
final class ScriptedExecutor: CollectorExecuting, @unchecked Sendable {
    private let lock = NSLock()
    var outcomes: [CollectorOutcome]
    var runCount = 0
    init(_ outcomes: [CollectorOutcome]) { self.outcomes = outcomes }
    func run(timeout: TimeInterval, maxOutputBytes: Int, maxErrorBytes: Int) -> CollectorOutcome {
        lock.lock()
        defer { lock.unlock() }
        runCount += 1
        if outcomes.isEmpty { return CollectorOutcome(kind: .failure("script exhausted"), elapsed: 0) }
        return outcomes.removeFirst()
    }
}

/// Gated executor: blocks on a semaphore for the specified 1-based invocation
/// so tests can assert mid-refresh `.loading` state deterministically.
final class GatedExecutor: CollectorExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [CollectorOutcome]
    private let blockOnCall: Int
    let enteredBlockedCall = DispatchSemaphore(value: 0)
    let releaseBlockedCall = DispatchSemaphore(value: 0)
    private var callIndex = 0

    init(_ outcomes: [CollectorOutcome], blockOnCall: Int) {
        self.outcomes = outcomes
        self.blockOnCall = blockOnCall
    }

    func waitForBlockedCall(timeoutSeconds: TimeInterval = 2) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [enteredBlockedCall] in
                let ok = enteredBlockedCall.wait(timeout: .now() + timeoutSeconds) == .success
                continuation.resume(returning: ok)
            }
        }
    }

    func run(timeout: TimeInterval, maxOutputBytes: Int, maxErrorBytes: Int) -> CollectorOutcome {
        lock.lock()
        callIndex += 1
        let shouldBlock = (callIndex == blockOnCall)
        lock.unlock()
        if shouldBlock {
            enteredBlockedCall.signal()
            _ = releaseBlockedCall.wait(timeout: .now() + 5)
        }
        lock.lock()
        defer { lock.unlock() }
        if outcomes.isEmpty { return CollectorOutcome(kind: .failure("script exhausted"), elapsed: 0) }
        return outcomes.removeFirst()
    }
}

/// Mode-recording executor: records every invoked CollectorRunMode and supports
/// optional gating on a specific 1-based invocation for coalescing tests.
final class ModeRecordingExecutor: CollectorExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [CollectorOutcome]
    private var _modes: [CollectorRunMode] = []
    private let blockOnCall: Int?
    let enteredBlockedCall = DispatchSemaphore(value: 0)
    let releaseBlockedCall = DispatchSemaphore(value: 0)

    init(_ outcomes: [CollectorOutcome], blockOnCall: Int? = nil) {
        self.outcomes = outcomes
        self.blockOnCall = blockOnCall
    }

    var modes: [CollectorRunMode] {
        lock.lock()
        defer { lock.unlock() }
        return _modes
    }

    func waitForBlockedCall(timeoutSeconds: TimeInterval = 2) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [enteredBlockedCall] in
                let ok = enteredBlockedCall.wait(timeout: .now() + timeoutSeconds) == .success
                continuation.resume(returning: ok)
            }
        }
    }

    func run(timeout: TimeInterval, maxOutputBytes: Int, maxErrorBytes: Int) -> CollectorOutcome {
        run(mode: .full, timeout: timeout, maxOutputBytes: maxOutputBytes, maxErrorBytes: maxErrorBytes)
    }

    func run(mode: CollectorRunMode, timeout: TimeInterval, maxOutputBytes: Int, maxErrorBytes: Int) -> CollectorOutcome {
        lock.lock()
        _modes.append(mode)
        let idx = _modes.count
        let shouldBlock = (blockOnCall == idx)
        lock.unlock()
        if shouldBlock {
            enteredBlockedCall.signal()
            _ = releaseBlockedCall.wait(timeout: .now() + 5)
        }
        lock.lock()
        defer { lock.unlock() }
        if outcomes.isEmpty { return CollectorOutcome(kind: .failure("script exhausted"), elapsed: 0) }
        return outcomes.removeFirst()
    }
}

/// Synthetic `HermesFileWatcher` for deterministic unit tests of watcher routing,
/// debouncing, coalescing, and clean teardown.
final class MockHermesFileWatcher: HermesFileWatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (HermesFileEventKind) -> Void)?
    private var _startCount = 0
    private var _stopCount = 0

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _startCount
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopCount
    }

    func start(handler: @escaping @Sendable (HermesFileEventKind) -> Void) {
        lock.lock()
        self.handler = handler
        _startCount += 1
        lock.unlock()
    }

    func stop() {
        lock.lock()
        handler = nil
        _stopCount += 1
        lock.unlock()
    }

    func emit(_ kind: HermesFileEventKind) {
        lock.lock()
        let h = handler
        lock.unlock()
        h?(kind)
    }
}

func jsonData(_ s: String) -> Data { Data(s.utf8) }

@MainActor
func drainModel(_ model: UsageModel, timeout: TimeInterval = 5) async -> Bool {
    // Wait until isLoading goes false after a refresh.
    let start = Date()
    while model.isLoading && Date().timeIntervalSince(start) < timeout {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return !model.isLoading
}

@main
struct I2Tests {
    static func main() async {
        // ---- JSON contract: decode ----
        print("I2: decode — happy path record")
        do {
            let json = """
            {"id":"hermes","name":"Hermes Agent","schemaVersion":1,"hasLocalStats":true,
             "todayPrompts":5,"todaySessions":2,"todayTotalTokens":1234,
             "recentDays":[{"date":"2026-09-13","messageCount":100}],
             "modelUsage":{"m":{"inputTokens":1,"outputTokens":2}},
             "providerUsage":{"nous":{"tokens":9,"estimatedCostUsd":0.5}},
             "details":{"truncated":false,"totals":{"tokens":999,"calls":10}}}
            """
            let rec = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(json))
            expect(rec?.todayTotalTokens == 1234, "todayTotalTokens decoded")
            expect(rec?.details?.totals?.calls == 10, "details.totals.calls decoded")
            expect(rec?.details?.truncated == false, "details.truncated decoded")
        }

        print("I2: decode — missing vs zero stay distinct")
        do {
            // hasLocalStats present=false, totals.calls absent vs 0.
            let a = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false}"))
            expect(a.hasLocalStats == false, "explicit false decodes as false")
            let b = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"details\":{\"totals\":{\"calls\":0,\"estimatedUsd\":null}}}"))
            expect(b.details?.totals?.calls == 0, "observed zero stays zero")
            expect(b.details?.totals?.estimatedUsd == nil, "null cost stays nil (unobserved)")
        }

        print("I2: decode — malformed JSON fails cleanly")
        do {
            let bad = try? JSONDecoder().decode(UsageRecord.self, from: jsonData("{\"nope\":"))
            expect(bad == nil, "malformed JSON rejected")
        }

        print("I2: decode — incompatible schema (array) fails")
        do {
            let bad = try? JSONDecoder().decode(UsageRecord.self, from: jsonData("[1,2,3]"))
            expect(bad == nil, "array payload rejected")
        }

        print("I2: decode — unknown extra keys tolerated")
        do {
            let ok = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"futureField\":{\"x\":1}}"))
            expect(ok?.hasLocalStats == true, "forward-compatible decode")
        }

        // ---- Lifecycle: success path ----
        print("I2/R6: lifecycle — success sets .success")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":42}")), elapsed: 0.1)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            let done = await drainModel(m)
            expect(done, "loading finished")
            expect(m.loadState == .success, "state .success, got \(m.loadState)")
            expect(m.record?.todayTotalTokens == 42, "record populated")
            expect(m.isStale == false, "not stale on success")
        }

        print("I2/R6: lifecycle — noData when hasLocalStats false")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false}")), elapsed: 0.05)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .noData, "state .noData, got \(m.loadState)")
        }

        print("I2/R6: lifecycle — failure with no prior record → .failed, warning on")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .failure("Collector exit 1: boom"), elapsed: 0.05)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .failed("Collector exit 1: boom"), "state .failed")
            expect(m.menuBarWarning, "menu bar warns on fresh failure")
            expect(m.record == nil, "no record retained")
        }

        print("I2/R6: lifecycle — failure AFTER success retains record, marks stale")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":7}")), elapsed: 0.05),
                    CollectorOutcome(kind: .failure("Collector timed out"), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .success, "first run succeeded")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            expect(m.isStale, "stale flag set after failed refresh")
            expect(m.record?.todayTotalTokens == 7, "previous record retained visibly")
            if case .stale = m.loadState { expect(true, "state .stale") }
            else { expect(false, "state .stale, got \(m.loadState)") }
            expect(m.menuBarWarning, "menu bar warns when stale")
        }

        print("I2/R6: lifecycle — malformed JSON after success → stale, not silent success")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true}")), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData("{\"truncated garbage")), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            expect(m.isStale, "parse failure marks stale")
            expect(m.errorText == "Could not parse collector output", "parse error surfaced")
        }

        print("I2/R2: lifecycle — truncated detail surfaces via decoded record")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"details\":{\"truncated\":true,\"totals\":{\"unknownCallRows\":3}}}")), elapsed: 0.05)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.record?.details?.truncated == true, "truncated flag decodes")
            expect(m.record?.details?.totals?.unknownCallRows == 3, "unknownCallRows decodes")
        }

        print("I2: lifecycle — subsequent refresh succeeds after failure (no wedged state)")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .failure("Collector exit 1"), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":9}")), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.isLoading == false, "isLoading cleared after failure")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            expect(m.loadState == .success, "recovery refresh succeeds")
            expect(m.isLoading == false, "isLoading cleared after recovery")
        }

        // ---- Formatting contract (R8 regression + nil-vs-zero) ----
        print("I2/R8: exactTokens formats with grouping")
        expect(exactTokens(3234511) == "3,234,511 tokens", "grouped, got \(exactTokens(3234511))")
        expect(exactTokens(0) == "0 tokens", "zero")

        // ---- Exact-integer formatting boundary (display-honesty regression) ----
        // NumberFormatter's decimal conversion of a DOUBLE-valued NSNumber
        // rounds at >=2^54 (its shortest round-trip decimal for 2^55 is
        // ...970 while the Double is bit-exact). The Int overload must be
        // exact at every boundary; the old Double path rendered
        // 36,028,797,018,963,968 as 36,028,797,018,963,970 — the pinned
        // regression below is the one that failed.
        print("I2/R8: integer-exact boundaries (2^53 cap, 2^54, 4x2^53)")
        expect(tokenCountString(9_007_199_254_740_992) == "9,007,199,254,740,992",
               "2^53 (collector cap) exact, got \(tokenCountString(9_007_199_254_740_992))")
        expect(tokenCountString(18_014_398_509_481_984) == "18,014,398,509,481,984",
               "2^54 exact (old Double path rendered ...980), got \(tokenCountString(18_014_398_509_481_984))")
        expect(tokenCountString(36_028_797_018_963_968) == "36,028,797,018,963,968",
               "4 x 2^53 = 2^55 exact (PINNED: old path rendered 36,028,797,018,963,970), got \(tokenCountString(36_028_797_018_963_968))")
        expect(exactTokens(36_028_797_018_963_968) == "36,028,797,018,963,968 tokens",
               "exactTokens Int overload exact at 2^55")
        expect(tokenCountString(9_007_199_254_740_993) == "9,007,199,254,740,993",
               "odd value above 2^53 (not representable in Double) still exact via Int, got \(tokenCountString(9_007_199_254_740_993))")

        // Negative handling: textual sign approach — drop the sign, group the
        // magnitude, prepend. Never negates n (which would trap on Int.min).
        // No model path produces negatives, but the function is ours and must
        // be correct at every input. Caught by @turing/@codie at 0550703.
        expect(tokenCountString(0) == "0", "zero")
        expect(tokenCountString(-123) == "-123", "negative 3 digits (coincidence case, was -,123 before guard)")
        expect(tokenCountString(-123456) == "-123,456", "negative 6 digits (coincidence case)")
        expect(tokenCountString(-123456789) == "-123,456,789", "negative 9 digits (was -,123,456,789 before guard)")
        expect(tokenCountString(Int.min) == "-9,223,372,036,854,775,808", "Int.min (traps negation form)")
        expect(tokenCountString(Int.max) == "9,223,372,036,854,775,807", "Int.max")
        expect(tokenCountString(9_007_199_254_740_993) == "9,007,199,254,740,993", "2^53+1 (odd value above 2^53)")

        print("I2/R3: compactCost nil vs zero")
        expect(compactCost(nil) == "—", "nil → em dash")
        expect(compactCost(0) == "$0.00", "zero → $0.00")
        expect(compactCost(0.005) == "$0.0050", "sub-cent precision, got \(compactCost(0.005))")

        print("I2: compactTokens bands")
        expect(compactTokens(999) == "999", "hundreds")
        expect(compactTokens(1500) == "1.5k", "1.5k, got \(compactTokens(1500))")
        expect(compactTokens(2500000) == "2.5M", "2.5M")

        // ---- A8: compactTokens rounding contract (audit t_d11f2784) ----
        // The displayed figure is asserted against the ORIGINAL integer via
        // an exact reference (displayed value reconstructed as an integer),
        // with the nominal half-step tolerance explicit in each assertion:
        // ±50 in 1k–9,999, ±500 in 10k–999,999, ±50,000 in the M band.
        // `displayedInt` reconstructs the integer the compact string claims
        // ("1.2k" → 1200, "146k" → 146_000, "5000000.2M" → 5_000_000_200_000);
        // the assertions then require |claimed − n| ≤ the band's half-step.
        func displayedInt(_ s: String) -> Int? {
            var str = s
            var scale = 1
            if str.hasSuffix("k") { scale = 1_000; str.removeLast() }
            else if str.hasSuffix("M") { scale = 1_000_000; str.removeLast() }
            else if str.hasSuffix("B") { scale = 1_000_000_000; str.removeLast() }
            let parts = str.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 1 || parts.count == 2,
                  let whole = Int(parts[0]) else { return nil }
            if parts.count == 1 {
                return whole * scale
            }
            guard parts[1].count == 1, let tenths = Int(parts[1]) else { return nil }
            return whole * scale + tenths * (scale / 10)
        }
        // Band boundaries (selected on the raw value).
        print("A8: compactTokens band boundaries")
        expect(compactTokens(999) == "999", "999 → unit band, got \(compactTokens(999))")
        expect(compactTokens(1_000) == "1.0k", "1,000 → 1.0k, got \(compactTokens(1_000))")
        expect(compactTokens(9_999) == "10.0k", "9,999 → 10.0k (known seam), got \(compactTokens(9_999))")
        expect(compactTokens(10_000) == "10k", "10,000 → 10k, got \(compactTokens(10_000))")
        expect(compactTokens(999_999) == "1000k", "999,999 → 1000k (known seam), got \(compactTokens(999_999))")
        expect(compactTokens(1_000_000) == "1.0M", "1,000,000 → 1.0M, got \(compactTokens(1_000_000))")
        expect(compactTokens(999_999_999) == "1000.0M", "999,999,999 → 1000.0M (known seam), got \(compactTokens(999_999_999))")
        expect(compactTokens(1_000_000_000) == "1.0B", "1,000,000,000 → 1.0B, got \(compactTokens(1_000_000_000))")
        // Ties-to-even at discriminating midpoints where the candidate rules
        // differ (half-away-from-zero would give .3 in each case).
        print("A8: compactTokens ties-to-even at midpoints")
        expect(compactTokens(1_250) == "1.2k", "1,250 → 1.2k (ties-to-even), got \(compactTokens(1_250))")
        expect(compactTokens(2_250) == "2.2k", "2,250 → 2.2k (ties-to-even), got \(compactTokens(2_250))")
        expect(compactTokens(1_250_000) == "1.2M", "1,250,000 → 1.2M (ties-to-even), got \(compactTokens(1_250_000))")
        expect(compactTokens(2_250_000) == "2.2M", "2,250,000 → 2.2M (ties-to-even), got \(compactTokens(2_250_000))")
        expect(compactTokens(1_250_000_000) == "1.2B", "1,250,000,000 → 1.2B (ties-to-even), got \(compactTokens(1_250_000_000))")
        expect(compactTokens(2_250_000_000) == "2.2B", "2,250,000,000 → 2.2B (ties-to-even), got \(compactTokens(2_250_000_000))")
        // Midpoint neighbours flip at the midpoint in every band, and the
        // error vs the original integer never exceeds the half-step.
        print("A8: compactTokens half-step error bound at midpoint neighbours")
        do {
            let kBandCases: [(Int, Int)] = [(1_249, 50), (1_251, 50), (2_249, 50), (2_251, 50)]
            for (n, halfStep) in kBandCases {
                let s = compactTokens(Double(n))
                let claimed = displayedInt(s)
                expect(claimed != nil, "parseable display for \(n): \(s)")
                if let claimed = claimed {
                    expect(abs(claimed - n) <= halfStep,
                           "k band |\(claimed) − \(n)| ≤ \(halfStep), display \(s)")
                }
            }
            expect(compactTokens(1_249) == "1.2k", "1,249 → 1.2k, got \(compactTokens(1_249))")
            expect(compactTokens(1_251) == "1.3k", "1,251 → 1.3k, got \(compactTokens(1_251))")
            let coarseBandCases: [(Int, Int)] = [(10_499, 500), (10_501, 500), (145_499, 500), (145_501, 500)]
            for (n, halfStep) in coarseBandCases {
                let s = compactTokens(Double(n))
                let claimed = displayedInt(s)
                expect(claimed != nil, "parseable display for \(n): \(s)")
                if let claimed = claimed {
                    expect(abs(claimed - n) <= halfStep,
                           "10k band |\(claimed) − \(n)| ≤ \(halfStep), display \(s)")
                }
            }
            expect(compactTokens(10_499) == "10k", "10,499 → 10k, got \(compactTokens(10_499))")
            expect(compactTokens(10_501) == "11k", "10,501 → 11k, got \(compactTokens(10_501))")
            expect(compactTokens(145_500) == "146k", "145,500 → 146k (midpoint rounds up), got \(compactTokens(145_500))")
            let mBandCases: [(Int, Int)] = [
                (5_249_999, 50_000), (5_250_000, 50_000), (5_250_001, 50_000),
                (999_250_000, 50_000),
            ]
            for (n, halfStep) in mBandCases {
                let s = compactTokens(Double(n))
                let claimed = displayedInt(s)
                expect(claimed != nil, "parseable display for \(n): \(s)")
                if let claimed = claimed {
                    expect(abs(claimed - n) <= halfStep,
                           "M band |\(claimed) − \(n)| ≤ \(halfStep), display \(s)")
                }
            }
            expect(compactTokens(5_249_999) == "5.2M", "5,249,999 → 5.2M, got \(compactTokens(5_249_999))")
            expect(compactTokens(5_250_001) == "5.3M", "5,250,001 → 5.3M, got \(compactTokens(5_250_001))")
            let bBandCases: [(Int, Int)] = [
                (1_249_999_999, 50_000_000), (1_250_000_000, 50_000_000), (1_250_000_001, 50_000_000),
                (5_000_249_999_999, 50_000_000), (5_000_250_000_000, 50_000_000), (5_000_250_000_001, 50_000_000),
                (9_007_199_250_000_000, 50_000_000),
            ]
            for (n, halfStep) in bBandCases {
                let s = compactTokens(Double(n))
                let claimed = displayedInt(s)
                expect(claimed != nil, "parseable display for \(n): \(s)")
                if let claimed = claimed {
                    expect(abs(claimed - n) <= halfStep,
                           "B band |\(claimed) − \(n)| ≤ \(halfStep), display \(s)")
                }
            }
            expect(compactTokens(1_249_999_999) == "1.2B", "1,249,999,999 → 1.2B, got \(compactTokens(1_249_999_999))")
            expect(compactTokens(1_250_000_001) == "1.3B", "1,250,000,001 → 1.3B, got \(compactTokens(1_250_000_001))")
            expect(compactTokens(5_000_249_999_999) == "5000.2B", "5,000,249,999,999 → 5000.2B, got \(compactTokens(5_000_249_999_999))")
            expect(compactTokens(5_000_250_000_001) == "5000.3B", "5,000,250,000,001 → 5000.3B, got \(compactTokens(5_000_250_000_001))")
            expect(compactTokens(9_007_199_250_000_000) == "9007199.2B", "2^53-band midpoint → 9007199.2B, got \(compactTokens(9_007_199_250_000_000))")
        }

        // ---- CollectorRunner.classify contract (shared with real executor) ----
        print("I2/R1: classify — timeout message")
        do {
            let o = CollectorRunner.classify(exitStatus: 0, timedOut: true, outputTruncated: false,
                                             data: Data(), stderrText: "", elapsed: 30)
            if case .failure(let m) = o.kind { expect(m.contains("timed out"), "timeout text") }
            else { expect(false, "expected failure") }
        }
        print("I2/R1: classify — nonzero exit includes stderr")
        do {
            let o = CollectorRunner.classify(exitStatus: 3, timedOut: false, outputTruncated: false,
                                             data: Data(), stderrText: "boom\n", elapsed: 1)
            if case .failure(let m) = o.kind { expect(m == "Collector exit 3: boom", "exit+stderr, got \(m)") }
            else { expect(false, "expected failure") }
        }
        print("I2/R1: classify — empty output is failure not empty success")
        do {
            let o = CollectorRunner.classify(exitStatus: 0, timedOut: false, outputTruncated: false,
                                             data: Data(), stderrText: "", elapsed: 1)
            if case .failure = o.kind { expect(true, "empty output fails") }
            else { expect(false, "empty output must not succeed") }
        }
        print("I2/R1: classify — truncated output refused")
        do {
            let o = CollectorRunner.classify(exitStatus: 0, timedOut: false, outputTruncated: true,
                                             data: Data([0x7B]), stderrText: "", elapsed: 1)
            if case .failure(let m) = o.kind { expect(m.contains("exceeded"), "truncation refused") }
            else { expect(false, "expected refusal") }
        }

        // ---- Aggregation shape: ModelUsage.totalTokens sums all buckets ----
        print("I2: ModelUsage.totalTokens aggregates all four buckets")
        do {
            let mu = ModelUsage(inputTokens: 100, outputTokens: 200,
                                cacheReadInputTokens: 300, cacheCreationInputTokens: 400)
            expect(mu.totalTokens == 1000, "sum = 1000, got \(mu.totalTokens)")
        }

        // ---- R3 regression: provider cost key-space mismatch ----
        print("I2/R3: REGRESSION — provider in totals but not in detail providers")
        do {
            // This is the bug: provider exists in providerUsage with legacy cost 0.0,
            // but is NOT in details.providers (key mismatch or absent).
            // Should return nil (unknown), not 0.0 (would display as "$0.00").
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"openrouter\":{\"tokens\":1000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{\"other\":{\"tokens\":500,\"estimatedUsd\":0.001}}}}"))
            let cost = resolveProviderCost(rec: rec, providerName: "openrouter", legacyCost: 0.0)
            expect(cost == nil, "returns nil (unknown) when provider not in details, not legacy 0.0")
        }

        print("I2/R3: key-space mismatch — whitespace normalization")
        do {
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"openrouter\":{\"tokens\":1000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{\" openrouter \":{\"tokens\":1000,\"estimatedUsd\":0.001}}}}"))
            let cost = resolveProviderCost(rec: rec, providerName: "openrouter", legacyCost: 0.0)
            expect(cost == 0.001, "normalizes whitespace and finds detail cost")
        }

        print("I2/R3: key-space mismatch — truncation normalization")
        do {
            let longKey = String(repeating: "a", count: 50)
            let truncatedKey = String(longKey.prefix(32))
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"\(truncatedKey)\":{\"tokens\":1000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{\"\(longKey)\":{\"tokens\":1000,\"estimatedUsd\":0.002}}}}"))
            let cost = resolveProviderCost(rec: rec, providerName: truncatedKey, legacyCost: 0.0)
            expect(cost == 0.002, "normalizes truncation and finds detail cost")
        }

        print("I2/R3: key-space mismatch — empty → local normalization")
        do {
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"local\":{\"tokens\":1000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{\"\":{\"tokens\":1000,\"estimatedUsd\":0.003}}}}"))
            let cost = resolveProviderCost(rec: rec, providerName: "local", legacyCost: 0.0)
            expect(cost == 0.003, "normalizes empty to local and finds detail cost")
        }

        print("I2/R3: duplicate normalized keys — no crash, conservative nil merge")
        do {
            // Two raw keys normalize to the same value: "nous" and " nous " → "nous"
            // One has a cost, the other is nil → merged must be nil (unknown), not the 0.05.
            // Before the uniquingKeysWith fix, this would crash with SIGTRAP (exit 133).
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"nous\":{\"tokens\":1000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{" +
                "\"nous\":{\"tokens\":500,\"estimatedUsd\":0.05}," +
                "\" nous \":{\"tokens\":300,\"estimatedUsd\":null}" +
                "}}}"
            ))
            let cost = resolveProviderCost(rec: rec, providerName: "nous", legacyCost: 0.0)
            expect(cost == nil, "duplicate normalized keys merge conservatively → nil (not crash)")
        }

        print("I2/R3: duplicate normalized keys — both agree on cost")
        do {
            // A6 CORRECTION (audit t_d11f2784): colliding detail buckets are
            // DISJOINT PARTIAL SUMS (upstream add_detail accumulates each
            // bucket additively), so equal costs must SUM, not de-duplicate.
            // This test previously asserted the undercount (keep one 0.01).
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"openrouter\":{\"tokens\":1000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{" +
                "\"openrouter\":{\"tokens\":500,\"estimatedUsd\":0.01}," +
                "\" openrouter \":{\"tokens\":300,\"estimatedUsd\":0.01}" +
                "}}}"
            ))
            let cost = resolveProviderCost(rec: rec, providerName: "openrouter", legacyCost: 0.0)
            expect(cost == 0.02, "equal-cost collision sums: 0.01 + 0.01 → 0.02, got \(cost.map { String($0) } ?? "nil")")
        }

        print("I2/R3: duplicate normalized keys — costs disagree → nil")
        do {
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"deepseek\":{\"tokens\":1000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{" +
                "\"deepseek\":{\"tokens\":500,\"estimatedUsd\":0.02}," +
                "\" deepseek\":{\"tokens\":300,\"estimatedUsd\":0.03}" +
                "}}}"
            ))
            // A6 CORRECTION: unequal disjoint partial sums ADD (0.02 + 0.03 = 0.05);
            // the previous "disagree → nil" reading treated them as duplicate
            // observations, which the upstream accumulation model refutes.
            let cost = resolveProviderCost(rec: rec, providerName: "deepseek", legacyCost: 0.0)
            expect(cost == 0.05, "unequal-cost collision sums disjoint partials: 0.02 + 0.03 → 0.05, got \(cost.map { String($0) } ?? "nil")")
        }
        
        print("")
        // ---- Accessibility label: day age derivation ----
        print("I2/#25: accessibility label — day age from updatedAt (fixed reference clock)")
        do {
            // #25: fixed reference date passed explicitly to every call so
            // crossing local midnight during test execution can never flake.
            let cal = Calendar.current
            var comps = DateComponents()
            comps.year = 2026; comps.month = 9; comps.day = 14
            comps.hour = 12; comps.minute = 0; comps.second = 0
            let fixedNow = cal.date(from: comps)!
            let label0 = dayAgeLabel(updatedAt: fixedNow, now: fixedNow)
            let label1 = dayAgeLabel(updatedAt: cal.date(byAdding: .day, value: -1, to: fixedNow)!, now: fixedNow)
            let label2 = dayAgeLabel(updatedAt: cal.date(byAdding: .day, value: -2, to: fixedNow)!, now: fixedNow)
            let label5 = dayAgeLabel(updatedAt: cal.date(byAdding: .day, value: -5, to: fixedNow)!, now: fixedNow)
            let labelNone = dayAgeLabel(updatedAt: nil, now: fixedNow)
            
            // Basic correctness
            expect(label0 == "today", "0 days → today")
            expect(label1 == "yesterday", "1 day → yesterday")
            expect(label2 == "2 days old", "2 days → 2 days old")
            expect(label5 == "5 days old", "5 days → 5 days old")
            expect(labelNone == "age unknown", "no record → age unknown")
            
            // Critical: aged records must NOT claim to be current
            expect(!label2.contains("today"), "2-day-old label must not contain 'today'")
            expect(!label2.contains("yesterday"), "2-day-old label must not contain 'yesterday'")
            expect(!label5.contains("today"), "5-day-old label must not contain 'today'")
            expect(!label5.contains("yesterday"), "5-day-old label must not contain 'yesterday'")
            expect(!labelNone.contains("today"), "missing record label must not contain 'today'")
            expect(!labelNone.contains("yesterday"), "missing record label must not contain 'yesterday'")
        }
        
        print("")
        // ---- Midnight boundary regression test ----
        print("I2: midnight boundary — record at 23:59, check at 00:01")
        do {
            // Create a fixed "now" at 2026-09-14 00:01
            let cal = Calendar.current
            var components = DateComponents()
            components.year = 2026
            components.month = 9
            components.day = 14
            components.hour = 0
            components.minute = 1
            let now = cal.date(from: components)!
            
            // Record timestamp: 2026-09-13 23:59 (2 minutes ago, but different calendar day)
            components.day = 13
            components.hour = 23
            components.minute = 59
            let recordTime = cal.date(from: components)!
            
            let label = dayAgeLabel(updatedAt: recordTime, now: now)
            
            // Must say "yesterday" (calendar day boundary), not "today" (elapsed time)
            expect(label == "yesterday", "midnight boundary: 23:59 record at 00:01 → yesterday, got \(label)")
        }

        print("")
        print("")
        // ---- A3: noStores state ----
        print("A3: collector noStores diagnostic → .noStores state")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .noStores("no Hermes Agent session store found"), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            if case .noStores = m.loadState { expect(true, "state .noStores") }
            else { expect(false, "state .noStores, got \(m.loadState)") }
            expect(m.record == nil, "no record retained")
            expect(m.menuBarWarning, "menu bar warns on noStores")
            expect(m.errorText?.contains("no Hermes") == true, "error text includes diagnostic")
        }

        print("A3: noStores AFTER success → stale with retained record")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":99}")), elapsed: 0.05),
                    CollectorOutcome(kind: .noStores("no Hermes Agent session store found"), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .success, "first run succeeded")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            expect(m.isStale, "stale flag set after noStores refresh")
            expect(m.record?.todayTotalTokens == 99, "previous record retained")
            if case .stale = m.loadState { expect(true, "state .stale after noStores") }
            else { expect(false, "state .stale after noStores, got \(m.loadState)") }
        }

        // ---- A3: unreadable state (hasLocalStats=false + truncated=true) ----
        print("A3: hasLocalStats=false + truncated=true → .unreadable state")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(
                        "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false,\"details\":{\"truncated\":true}}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            if case .unreadable = m.loadState { expect(true, "state .unreadable") }
            else { expect(false, "state .unreadable, got \(m.loadState)") }
            expect(m.menuBarWarning, "menu bar warns on unreadable")
            // F2: do NOT store record — unreadable envelope is error, not data
            expect(m.record == nil, "no record stored for unreadable (F2)")
        }

        print("A3: unreadable AFTER success → stale with retained record")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":77}")), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false,\"details\":{\"truncated\":true}}")), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .success, "first run succeeded")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            expect(m.isStale, "stale flag set after unreadable refresh")
            expect(m.record?.todayTotalTokens == 77, "previous record retained")
        }

        // ---- A3: genuine noData still works ----
        print("A3: genuine noData (hasLocalStats=false, truncated=false) still works")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(
                        "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false,\"details\":{\"truncated\":false}}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .noData, "state .noData")
            expect(!m.menuBarWarning, "menu bar does not warn on genuine noData")
        }

        // ---- A3: classify recognizes no-store diagnostic ----
        print("A3: CollectorRunner.classify recognizes no-store diagnostic")
        do {
            let o = CollectorRunner.classify(exitStatus: 1, timedOut: false, outputTruncated: false,
                                             data: Data(), stderrText: "hermes-usage: no Hermes Agent session store found (looked in /foo)", elapsed: 0.5)
            if case .noStores(let msg) = o.kind {
                expect(msg.contains("no Hermes Agent session store found"), "noStores diagnostic classified, got \(msg)")
            } else {
                expect(false, "expected .noStores, got \(o.kind)")
            }
        }

        print("A3: classify — other exit 1 still generic failure")
        do {
            let o = CollectorRunner.classify(exitStatus: 1, timedOut: false, outputTruncated: false,
                                             data: Data(), stderrText: "some other error", elapsed: 0.5)
            if case .failure = o.kind { expect(true, "other exit 1 is generic failure") }
            else { expect(false, "expected .failure, got \(o.kind)") }
        }

        // ---- A6: empty object rejected ----
        print("A6: empty object {} rejected, previous record retained as stale")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":500}")), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData("{}")), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .success, "first load succeeds")
            expect(m.record?.todayTotalTokens == 500, "record has 500 tokens")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            expect(m.isStale, "after empty object, model is stale")
            expect(m.record?.todayTotalTokens == 500, "previous record retained (500 tokens)")
            if case .stale(let msg) = m.loadState {
                expect(msg.contains("not recognized") || msg.contains("unrecognized"), "stale message mentions unrecognized format, got \(msg)")
            } else {
                expect(false, "loadState should be .stale, got \(m.loadState)")
            }
        }

        print("A6: empty object {} rejected on first load → .unrecognized")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            if case .unrecognized = m.loadState { expect(true, "state .unrecognized on first load") }
            else { expect(false, "state .unrecognized, got \(m.loadState)") }
            expect(m.record == nil, "no record stored for unrecognized")
            expect(m.menuBarWarning, "menu bar warns on unrecognized")
        }

        // A6: valid JSON without producer identity rejected
        print("A6: valid JSON without producer identity (no id/name) rejected")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"hasLocalStats\":true,\"todayTotalTokens\":100}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            if case .unrecognized = m.loadState { expect(true, "state .unrecognized without identity") }
            else { expect(false, "state .unrecognized, got \(m.loadState)") }
        }

        // A6: valid JSON with id/name but missing hasLocalStats rejected
        print("A6: valid JSON with id/name but missing hasLocalStats rejected")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"todayTotalTokens\":200}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            if case .unrecognized = m.loadState { expect(true, "state .unrecognized without hasLocalStats") }
            else { expect(false, "state .unrecognized, got \(m.loadState)") }
        }

        // A6: recovery after unrecognized
        print("A6: recovery after unrecognized → success")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{}")), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":300}")), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            if case .unrecognized = m.loadState { expect(true, "first load unrecognized") }
            else { expect(false, "first load unrecognized, got \(m.loadState)") }
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            expect(m.loadState == .success, "recovery succeeds")
            expect(m.record?.todayTotalTokens == 300, "recovered record has 300 tokens")
            expect(!m.isStale, "not stale after recovery")
        }

        // A6: valid accounts-only record (hasLocalStats=false, no local stats) accepted
        print("A6: valid accounts-only record (hasLocalStats=false, truncated=false) accepted")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(
                        "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false,\"details\":{\"truncated\":false}}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .noData, "accounts-only → .noData (no local stats)")
            expect(!m.menuBarWarning, "no warning for accounts-only")
        }

        // A6: wrong producer/version rejected
        print("A6: wrong producer (different id/name) rejected")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":400}")), elapsed: 0.05),
                    // Fixture differs ONLY in id/name — keeps todayTotalTokens to isolate identity rejection
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"other-agent\",\"name\":\"Other Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":400}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            // First load succeeds with valid producer
            expect(m.loadState == .success, "first valid load succeeds")
            expect(m.record?.todayTotalTokens == 400, "valid record has 400 tokens")
            // Trigger second refresh to consume the wrong-producer outcome
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            // Second load with wrong producer is rejected with structured diagnostic (#8.13)
            if case .stale(let msg) = m.loadState {
                expect(msg.hasPrefix("Usage format not recognized:"), "wrong producer makes model stale with diagnostic: \(msg)")
            } else {
                expect(false, "wrong producer makes model stale, got \(m.loadState)")
            }
            expect(m.record?.todayTotalTokens == 400, "previous valid record retained (400 tokens)")
        }

        // A6b: wrong name only (correct id, correct schemaVersion) rejected
        print("A6b: wrong name only rejected")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":500}")), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Not Hermes\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":500}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .success, "valid load succeeds")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            if case .stale(let msg) = m.loadState {
                expect(msg.hasPrefix("Usage format not recognized:") && msg.contains("unexpected name 'Not Hermes'"),
                       "wrong name makes model stale with diagnostic: \(msg)")
            } else {
                expect(false, "wrong name makes model stale, got \(m.loadState)")
            }
            expect(m.record?.todayTotalTokens == 500, "previous valid record retained")
        }

        // A6c: wrong schemaVersion (correct id, correct name) rejected
        print("A6c: wrong schemaVersion rejected")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":600}")), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":99,\"hasLocalStats\":true,\"todayTotalTokens\":600}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .success, "valid load succeeds")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            if case .stale(let msg) = m.loadState {
                expect(msg.hasPrefix("Usage format not recognized:") && msg.contains("unsupported schemaVersion 99"),
                       "unsupported schemaVersion makes model stale with diagnostic: \(msg)")
            } else {
                expect(false, "unsupported schemaVersion makes model stale, got \(m.loadState)")
            }
            expect(m.record?.todayTotalTokens == 600, "previous valid record retained")
        }

        // A6d: wrong id only (correct name, correct schemaVersion) rejected
        print("A6d: wrong id only rejected")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":700}")), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData("{\"id\":\"not-hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":700}")), elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .success, "valid load succeeds")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            if case .stale(let msg) = m.loadState {
                expect(msg.hasPrefix("Usage format not recognized:") && msg.contains("unexpected id 'not-hermes'"),
                       "wrong id makes model stale with diagnostic: \(msg)")
            } else {
                expect(false, "wrong id makes model stale, got \(m.loadState)")
            }
            expect(m.record?.todayTotalTokens == 700, "previous valid record retained")
        }

        // B2: taskSortPriority
        print("B2: taskSortPriority")
        do {
            expect(taskSortPriority("other") == 100, "'other' has priority 100")
            expect(taskSortPriority("unknown") == 90, "'unknown' has priority 90")
            expect(taskSortPriority("ordinary") == 80, "'ordinary' has priority 80")
            expect(taskSortPriority("custom-task") == 0, "custom tasks have priority 0")
            expect(taskSortPriority("another-task") == 0, "custom tasks have priority 0")
        }

        // B2: taskLabel
        print("B2: taskLabel")
        do {
            expect(taskLabel("ordinary") == "Ordinary", "'ordinary' → 'Ordinary'")
            expect(taskLabel("unknown") == "Unknown", "'unknown' → 'Unknown'")
            expect(taskLabel("other") == "Other", "'other' → 'Other'")
            expect(taskLabel("custom-task") == "custom-task", "custom tasks pass through")
            expect(taskLabel("medical-consult") == "medical-consult", "custom tasks pass through")
        }

        // B3: formatRecordedCost
        print("B3: formatRecordedCost")
        do {
            expect(formatRecordedCost(nil) == "Recorded cost unavailable", "nil → 'Recorded cost unavailable'")
            let cost10 = formatRecordedCost(10.0)
            expect(cost10.contains("$10.00"), "10.0 → contains '$10.00'")
            expect(cost10.contains("database observation"), "10.0 → contains 'database observation'")
            expect(cost10.contains("not invoice reconciliation"), "10.0 → qualifies 'not invoice reconciliation'")
        }

        // B3: formatRowStatusBreakdown
        print("B3: formatRowStatusBreakdown")
        do {
            expect(formatRowStatusBreakdown(nil) == nil, "nil → nil")
            expect(formatRowStatusBreakdown([:]) == nil, "empty dict → nil")
            let mixed = formatRowStatusBreakdown(["estimated": 5, "actual": 3])
            expect(mixed?.contains("5 with estimated cost") == true, "mixed: contains '5 with estimated cost'")
            expect(mixed?.contains("3 with actual cost") == true, "mixed: contains '3 with actual cost'")
            let single = formatRowStatusBreakdown(["estimated": 10])
            expect(single == "10 with estimated cost", "single status formatted correctly")
            expect(formatRowStatusBreakdown(["unknown": 0, "estimated": 0]) == nil, "all-zero → nil")
        }

        // B3: formatCallAvailability
        print("B3: formatCallAvailability")
        do {
            expect(formatCallAvailability(calls: nil, unknownCallRows: nil) == "Calls unavailable", "nil calls → 'Calls unavailable'")
            expect(formatCallAvailability(calls: 100, unknownCallRows: nil) == "100 reported calls", "100 calls, no unknown → '100 reported calls'")
            let withUnknown = formatCallAvailability(calls: 50, unknownCallRows: 5)
            expect(withUnknown == "50 reported calls; call count unavailable for 5 usage rows", "50 calls with 5 unknown rows")
            let singular = formatCallAvailability(calls: 10, unknownCallRows: 1)
            expect(singular == "10 reported calls; call count unavailable for 1 usage row", "10 calls with 1 unknown row (singular)")
        }

        // F6: formatCallCoverageWarning
        print("F6: formatCallCoverageWarning")
        do {
            let singular = formatCallCoverageWarning(unknownCallRows: 1)
            expect(singular == "Call count unavailable for 1 usage row", "singular: 1 row")
            let plural = formatCallCoverageWarning(unknownCallRows: 5)
            expect(plural == "Call count unavailable for 5 usage rows", "plural: 5 rows")
            // Verify it matches the phrasing in formatCallAvailability
            let avail = formatCallAvailability(calls: 100, unknownCallRows: 3)
            expect(avail.contains("call count unavailable for 3 usage rows"), "matches formatCallAvailability phrasing")
        }

        // F2: repeated unreadable must stay .unreadable, not become false saved-results
        print("F2: repeated unreadable stays .unreadable (no false saved-results)")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(
                        "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false,\"details\":{\"truncated\":true}}")), elapsed: 0.05),
                    CollectorOutcome(kind: .success(jsonData(
                        "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false,\"details\":{\"truncated\":true}}")), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            if case .unreadable = m.loadState { expect(true, "first unreadable → .unreadable") }
            else { expect(false, "first unreadable → .unreadable, got \(m.loadState)") }
            expect(m.record == nil, "no record after first unreadable")
            // Retry: second unreadable must still be .unreadable, not .stale
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            if case .unreadable = m.loadState { expect(true, "second unreadable stays .unreadable (F2)") }
            else { expect(false, "second unreadable stays .unreadable (F2), got \(m.loadState)") }
            expect(m.record == nil, "still no record after repeated unreadable (F2)")
        }

        // F5: hasNilProviderCost detects nil cost in provider rows
        print("F5: hasNilProviderCost detects nil provider costs")
        do {
            let noProviders = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"details\":{\"totals\":{\"estimatedUsd\":1.5}}}"))
            expect(!hasNilProviderCost(noProviders), "no providerUsage → false")

            let allKnown = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.5},\"p2\":{\"tokens\":50,\"estimatedCostUsd\":0.25}}}"))
            expect(!hasNilProviderCost(allKnown), "all providers have costs → false")

            let mixedCosts = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.5},\"p2\":{\"tokens\":50,\"estimatedCostUsd\":null}}}"))
            expect(hasNilProviderCost(mixedCosts), "mixed costs (one nil) → true (F5)")

            let allNil = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100},\"p2\":{\"tokens\":50}}}"))
            expect(hasNilProviderCost(allNil), "all providers nil cost → true (F5)")

            // F5 regression: nil detail with non-nil legacy zero. This is the exact
            // @ui-consultant reproducer — legacy says $0.00, detail says unobserved.
            // resolveProviderCost must return nil; hasNilProviderCost must fire.
            let nilDetailNonNilLegacy = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":1.46},\"providers\":{\"anthropic\":{\"estimatedUsd\":null}}}," +
                "\"providerUsage\":{\"anthropic\":{\"tokens\":100,\"estimatedCostUsd\":0.0}}}"))
            expect(hasNilProviderCost(nilDetailNonNilLegacy), "nil detail + non-nil legacy zero → true (F5 regression)")
            expect(resolveProviderCost(rec: nilDetailNonNilLegacy, providerName: "anthropic", legacyCost: 0.0) == nil, "resolveProviderCost returns nil for nil detail (F5)")

            // F5 invariant: displayed unavailable cost implies legend, EVEN when aggregate is known
            // Real-world fixture: Anthropic row shows "—" (nil detail), OpenRouter shows "$0.00" (known zero),
            // aggregate is $1.46 (known). Legend "— Cost unavailable; not zero" MUST still appear.
            let realWorldMixed = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":1.46},\"providers\":{\"anthropic\":{\"estimatedUsd\":null},\"openrouter\":{\"estimatedUsd\":0.0}}}," +
                "\"providerUsage\":{\"anthropic\":{\"tokens\":100,\"estimatedCostUsd\":0.0},\"openrouter\":{\"tokens\":200,\"estimatedCostUsd\":0.0}}}"))
            expect(hasNilProviderCost(realWorldMixed), "F5 invariant: any nil provider detail → legend shown (aggregate known, legacy zero)")
        }

        // t_d59ed1ce: qualified totals cost chip — gate true/false × totals
        // non-nil/nil × unknown=0/>0, plus $0.00-not-qualified.
        print("t_d59ed1ce: totalsCostChipText / totalsCostChipHelp gate matrix")
        do {
            func record(_ json: String) -> UsageRecord {
                try! JSONDecoder().decode(UsageRecord.self, from: jsonData(json))
            }

            // 1. Gate false, totals non-nil, no unknown rows → verbatim, unqualified.
            let clean = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":1.46,\"latestStatusRows\":{\"estimated\":2,\"actual\":0,\"included\":0,\"unknown\":0}}," +
                "\"providers\":{\"anthropic\":{\"estimatedUsd\":1.46}}}," +
                "\"providerUsage\":{\"anthropic\":{\"tokens\":100,\"estimatedCostUsd\":1.46}}}")
            expect(!hasUnknownCostContributor(clean), "clean → gate false")
            expect(totalsCostChipText(clean) == "$1.46", "clean → unqualified $1.46, got \(totalsCostChipText(clean))")
            expect(totalsCostChipHelp(clean) == "Recorded estimate: $1.46; costs may be unreported by some providers",
                   "clean → recorded-estimate help, got \(totalsCostChipHelp(clean))")

            // 2. Gate true via nil provider cost, collector also reports unknown=1.
            //    This is the card's exact scenario: totals sums only known rows.
            let nilContributor = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.02,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":1}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.01},\"p2\":{\"estimatedUsd\":null}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.01},\"p2\":{\"tokens\":50,\"estimatedCostUsd\":null}}}")
            expect(hasUnknownCostContributor(nilContributor), "one nil provider → gate true")
            expect(hasNilProviderCost(nilContributor), "same predicate as :1854 legend → legend also shows (chip/legend agree)")
            expect(totalsCostChipText(nilContributor) == "≥ $0.02", "qualified chip ≥ $0.02, got \(totalsCostChipText(nilContributor))")
            expect(totalsCostChipHelp(nilContributor) == "Sum of known providers; 1 usage row with unknown cost — total may be higher",
                   "qualified help with N from latestStatusRows, got \(totalsCostChipHelp(nilContributor))")

            // 3. Gate true via latestStatusRows.unknown ONLY — provider-level
            //    fold clean (all rows have costs) but the collector knows it
            //    has unknown rows. N comes from the status breakdown (2).
            let statusOnlyUnknown = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.03,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":2}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.03}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.03}}}")
            expect(!hasNilProviderCost(statusOnlyUnknown), "provider fold clean → F5 legend predicate false")
            expect(hasUnknownCostContributor(statusOnlyUnknown), "unknown status row → gate still true")
            expect(totalsCostChipText(statusOnlyUnknown) == "≥ $0.03", "status-only unknown → qualified chip, got \(totalsCostChipText(statusOnlyUnknown))")
            expect(unknownCostContributorCount(statusOnlyUnknown) == 2, "N prefers latestStatusRows.unknown = 2")

            // 4. Gate true via nil providers, NO status breakdown → N falls
            //    back to counting nil-cost provider rows (2 nil).
            let nilProvidersNoStatus = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.04},\"providers\":{\"p1\":{\"estimatedUsd\":0.04}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.04}," +
                "\"p2\":{\"tokens\":50,\"estimatedCostUsd\":null},\"p3\":{\"tokens\":10,\"estimatedCostUsd\":null}}}")
            expect(hasUnknownCostContributor(nilProvidersNoStatus), "nil provider rows → gate true")
            expect(unknownCostContributorCount(nilProvidersNoStatus) == 2, "N falls back to nil-provider count = 2, got \(unknownCostContributorCount(nilProvidersNoStatus))")
            expect(totalsCostChipHelp(nilProvidersNoStatus) == "Sum of known providers; 2 providers with unknown cost — total may be higher",
                   "fallback-N help, got \(totalsCostChipHelp(nilProvidersNoStatus))")

            // t_f48b329a: one unknown provider can represent several usage rows.
            let ghost = record(#"{"id":"hermes","name":"Hermes Agent","schemaVersion":1,"hasLocalStats":true,"details":{"totals":{"estimatedUsd":0.01,"latestStatusRows":{"estimated":1,"unknown":3}},"providers":{"known":{"estimatedUsd":0.01},"ghost":{"estimatedUsd":null}}},"providerUsage":{"known":{"tokens":100,"estimatedCostUsd":0.01},"ghost":{"tokens":30,"estimatedCostUsd":null}}}"#)
            let ghostHelp = "Sum of known providers; 3 usage rows with unknown cost — total may be higher"
            expect(totalsCostChipHelp(ghost) == ghostHelp, "three unknown rows, not three providers: exact help")
            let disclosure = formatRowStatusBreakdown(ghost.details?.totals?.latestStatusRows)
            expect(disclosure == "1 with estimated cost, 3 usage rows with unknown cost", "disclosure names the same usage-row unit")
            expect(totalsCostChipHelp(ghost).contains(disclosure!.components(separatedBy: ", ").last!), "chip and disclosure share identical unknown-cost wording")
            expect(totalsCostChipText(ghost) == "≥ $0.01", "collector-realistic ghost retains glyph and value")
            expect(formatRowStatusBreakdown(["unknown": 1]) == "1 usage row with unknown cost", "singular disclosure agrees with singular chip help")
            expect(totalsCostChipHelp(statusOnlyUnknown) == "Sum of known providers; 2 usage rows with unknown cost — total may be higher", "numeric provider with unknown observations still counts usage rows")
            let zeroStatus = record(#"{"id":"hermes","name":"Hermes Agent","details":{"totals":{"estimatedUsd":0.01,"latestStatusRows":{"unknown":0}},"providers":{"known":{"estimatedUsd":0.01}}},"providerUsage":{"known":{"estimatedCostUsd":0.01},"ghost":{"estimatedCostUsd":null}}}"#)
            expect(totalsCostChipHelp(zeroStatus) == "Sum of known providers; 1 provider with unknown cost — total may be higher", "zero unknown observations uses singular provider fallback")

            // Keep the imported native-capture manifest tied to rendered helpers (#22 + Tier 3).
            let fixtureRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/TotalsChip")
            let manifest = try! JSONSerialization.jsonObject(with: Data(contentsOf: fixtureRoot.appendingPathComponent("manifest.json"))) as! [String: Any]
            let expectations = manifest["totals_expectations"] as! [String: [String: Any]]
            let expectedFixtureNames = Set([
                "t9-qualified-chip.json",
                "t9-widest-qualified.json",
                "t9-collector-realistic.json",
                "t9-current-collector.json",
                "t9-zero-known.json",
                "t9-tier3-comprehensive.json",
            ])
            expect(expectations.count == 6 && Set(expectations.keys) == expectedFixtureNames,
                   "all five pinned fixtures plus t9-tier3-comprehensive retained in manifest")
            for name in expectations.keys.sorted() {
                let fixture = try! JSONDecoder().decode(UsageRecord.self, from: Data(contentsOf: fixtureRoot.appendingPathComponent(name)))
                let exp = expectations[name]!
                expect(totalsCostChipHelp(fixture) == exp["expect_cost_chip_help"] as? String, "\(name): current capture help expectation")
                expect(totalsCostChipText(fixture) == exp["expect_total_cost_chip"] as? String, "\(name): capture glyph/value unchanged")
                if let expectedTokensChip = exp["expect_total_tokens_chip"] as? String {
                    expect(totalsTokensDisplay(fixture).value == expectedTokensChip,
                           "\(name): total tokens chip == '\(expectedTokensChip)', got '\(totalsTokensDisplay(fixture).value)'")
                }
                if exp.keys.contains("expect_cost_legend") {
                    let expectLegend = (exp["expect_cost_legend"] as? String) != nil
                    let actualLegend = shouldShowCostUnavailableLegend(fixture)
                    expect(actualLegend == expectLegend, "\(name): cost legend visibility matches (\(actualLegend))")
                }
                if let providers = fixture.providerUsage {
                    let sortedProviders = providers.keys.sorted()
                    if let expectedProviderCost = exp["expect_provider_row_cost"] as? String,
                       let firstProvider = sortedProviders.first {
                        let resolved = resolveProviderCost(rec: fixture, providerName: firstProvider,
                                                           legacyCost: providers[firstProvider]?.estimatedCostUsd)
                        expect(compactCost(resolved) == expectedProviderCost,
                               "\(name): first provider row cost == '\(expectedProviderCost)', got '\(compactCost(resolved))'")
                    }
                    // Verify every provider in the fixture (not just `.first`) resolves cleanly (#6).
                    for providerName in sortedProviders {
                        let usage = providers[providerName]!
                        let breakdown = resolveProviderCostBreakdown(rec: fixture, providerName: providerName, usage: usage)
                        let disp = providerCostDisplay(estimatedUsd: breakdown.estimatedUsd, actualUsd: breakdown.actualUsd)
                        if let actual = breakdown.actualUsd {
                            expect(disp.value == compactCost(actual) && disp.sublabel == "actual",
                                   "\(name)/\(providerName): actual cost renders '\(compactCost(actual))' (actual), got '\(disp.value)'/\(disp.sublabel ?? "nil")")
                        } else if let est = breakdown.estimatedUsd {
                            expect(disp.value == compactCost(est) && disp.sublabel == nil,
                                   "\(name)/\(providerName): estimated cost renders '\(compactCost(est))', got '\(disp.value)'/\(disp.sublabel ?? "nil")")
                        } else {
                            expect(disp.value == "—" && disp.sublabel == nil,
                                   "\(name)/\(providerName): nil cost renders '—', got '\(disp.value)'")
                        }
                    }
                    if name == "t9-tier3-comprehensive.json" {
                        expect(Set(sortedProviders) == Set(["anthropic", "openrouter", "nous", "local"]),
                               "\(name): all 4 providers present and verified")
                        let orBreak = resolveProviderCostBreakdown(rec: fixture, providerName: "openrouter", usage: providers["openrouter"]!)
                        expect(orBreak.estimatedUsd == nil && orBreak.actualUsd == 2.35,
                               "\(name)/openrouter: actualCostUsd 2.35 verified")
                    }
                }
            }

            // 5. Totals nil → "—" and unrecorded help, unchanged regardless of gate.
            let nilTotals = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":null,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":1}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":null}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":null}}}")
            expect(hasUnknownCostContributor(nilTotals), "gate true (unknown contributors present)")
            expect(totalsCostChipText(nilTotals) == "—", "totals nil → em dash even when gate true, got \(totalsCostChipText(nilTotals))")
            expect(totalsCostChipHelp(nilTotals) == "Cost unavailable; not zero — no estimate reported",
                   "totals nil help unchanged, got \(totalsCostChipHelp(nilTotals))")

            // 6. Genuine $0.00 with NO unknowns must render "$0.00", not qualified —
            //    the gate is about unknown contributors, not about zero.
            let zeroKnown = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.0,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":1,\"unknown\":0}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.0}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.0}}}")
            expect(!hasUnknownCostContributor(zeroKnown), "$0.00 all-known → gate false")
            expect(totalsCostChipText(zeroKnown) == "$0.00", "$0.00 stays $0.00, got \(totalsCostChipText(zeroKnown))")

            // 7. $0.00 WITH an unknown contributor → gate fires (a known floor of
            //    zero plus unknowns is still "may be higher").
            let zeroUnknown = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.0,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":1}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.0},\"p2\":{\"estimatedUsd\":null}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.0},\"p2\":{\"tokens\":50,\"estimatedCostUsd\":null}}}")
            expect(hasUnknownCostContributor(zeroUnknown), "$0.00 + unknown contributor → gate true")
            expect(totalsCostChipText(zeroUnknown) == "≥ $0.00", "zero floor still qualified, got \(totalsCostChipText(zeroUnknown))")

            // 8. No details at all → gate from legacy providerUsage nil row; chip —.
            let noDetails = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":null}}}")
            expect(hasUnknownCostContributor(noDetails), "legacy nil cost row → gate true")
            expect(totalsCostChipText(noDetails) == "—", "no totals → em dash, got \(totalsCostChipText(noDetails))")
        }

        // t_86335d26: the clipboard receipt mirrors the totals-chip
        // unknown-cost qualifier — same gate, same "≥" number, same wording —
        // while fully-known receipts stay byte-identical and the per-provider
        // surface stays the unqualified aggregate count (accepted behavior).
        print("t_86335d26: formatUsageReceipt mirrors totals-chip qualifier")
        do {
            func record(_ json: String) -> UsageRecord {
                try! JSONDecoder().decode(UsageRecord.self, from: jsonData(json))
            }
            func estLine(_ receipt: String) -> String {
                receipt.components(separatedBy: "\n").first { $0.hasPrefix("Estimated cost: ") } ?? "<no Estimated cost line>"
            }

            // 1. Gate false × totals non-nil (fully known) → byte-identical line.
            let clean = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":1.46,\"latestStatusRows\":{\"estimated\":2,\"actual\":0,\"included\":0,\"unknown\":0}}," +
                "\"providers\":{\"anthropic\":{\"estimatedUsd\":1.46}}}," +
                "\"providerUsage\":{\"anthropic\":{\"tokens\":100,\"estimatedCostUsd\":1.46}}}")
            let cleanReceipt = formatUsageReceipt(clean, loadState: .success, launchScope: .appDefaultRoot)
            expect(estLine(cleanReceipt) == "Estimated cost: $1.46 (not invoice reconciliation)",
                   "fully-known receipt line unchanged, got \(estLine(cleanReceipt))")
            expect(!cleanReceipt.contains("≥") && !cleanReceipt.contains("sum of known providers"),
                   "fully-known receipt carries no qualifier")

            // 2. Gate true via nil provider cost (+unknown=1) → chip-exact mirror.
            let nilContributor = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.02,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":1}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.01},\"p2\":{\"estimatedUsd\":null}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.01},\"p2\":{\"tokens\":50,\"estimatedCostUsd\":null}}}")
            let qualifiedReceipt = formatUsageReceipt(nilContributor, loadState: .success, launchScope: .appDefaultRoot)
            expect(estLine(qualifiedReceipt) == "Estimated cost: ≥ $0.02 (sum of known providers; 1 usage row with unknown cost — total may be higher; not invoice reconciliation)",
                   "nil-contributor receipt mirrors chip number+wording, got \(estLine(qualifiedReceipt))")
            expect(qualifiedReceipt.contains(totalsCostChipText(nilContributor)),
                   "receipt embeds the chip's exact qualified number '\(totalsCostChipText(nilContributor))'")

            // 3. Gate true via latestStatusRows.unknown only (provider fold clean).
            let statusOnlyUnknown = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.03,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":2}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.03}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.03}}}")
            let statusReceipt = formatUsageReceipt(statusOnlyUnknown, loadState: .success, launchScope: .appDefaultRoot)
            expect(estLine(statusReceipt) == "Estimated cost: ≥ $0.03 (sum of known providers; 2 usage rows with unknown cost — total may be higher; not invoice reconciliation)",
                   "status-only unknown mirrors chip with usage-row count, got \(estLine(statusReceipt))")
            expect(statusReceipt.contains(totalsCostChipText(statusOnlyUnknown)),
                   "status-only receipt embeds chip number '\(totalsCostChipText(statusOnlyUnknown))'")

            // 4. Gate true via nil providers, no status breakdown → provider-count wording.
            let nilProvidersNoStatus = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.04},\"providers\":{\"p1\":{\"estimatedUsd\":0.04}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.04}," +
                "\"p2\":{\"tokens\":50,\"estimatedCostUsd\":null},\"p3\":{\"tokens\":10,\"estimatedCostUsd\":null}}}")
            let fallbackReceipt = formatUsageReceipt(nilProvidersNoStatus, loadState: .success, launchScope: .appDefaultRoot)
            expect(estLine(fallbackReceipt) == "Estimated cost: ≥ $0.04 (sum of known providers; 2 providers with unknown cost — total may be higher; not invoice reconciliation)",
                   "fallback count mirrors chip provider wording, got \(estLine(fallbackReceipt))")

            // 5. Genuine $0.00 with no unknowns stays unqualified — zero is not the gate.
            let zeroKnown = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.0,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":1,\"unknown\":0}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.0}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.0}}}")
            let zeroReceipt = formatUsageReceipt(zeroKnown, loadState: .success, launchScope: .appDefaultRoot)
            expect(estLine(zeroReceipt) == "Estimated cost: $0.00 (not invoice reconciliation)",
                   "genuine zero stays unqualified, got \(estLine(zeroReceipt))")
            expect(!zeroReceipt.contains("≥"), "genuine zero carries no ≥ glyph")

            // 6. $0.00 WITH an unknown contributor → qualified floor, chip parity.
            let zeroUnknown = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.0,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":1}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.0},\"p2\":{\"estimatedUsd\":null}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.0},\"p2\":{\"tokens\":50,\"estimatedCostUsd\":null}}}")
            let zeroQualified = formatUsageReceipt(zeroUnknown, loadState: .success, launchScope: .appDefaultRoot)
            expect(estLine(zeroQualified) == "Estimated cost: ≥ $0.00 (sum of known providers; 1 usage row with unknown cost — total may be higher; not invoice reconciliation)",
                   "zero floor qualified like the chip, got \(estLine(zeroQualified))")

            // 7. Gate true × totals nil → no number exists; "unavailable" unchanged.
            let nilTotals = record(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":null,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":1}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":null}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":null}}}")
            let nilTotalsReceipt = formatUsageReceipt(nilTotals, loadState: .success, launchScope: .appDefaultRoot)
            expect(estLine(nilTotalsReceipt) == "Estimated cost: unavailable",
                   "nil totals stays 'unavailable' even when gate true, got \(estLine(nilTotalsReceipt))")
            expect(!nilTotalsReceipt.contains("≥"), "no ≥ glyph when there is no number to qualify")

            // 8. Stale load state: the retained record still carries the qualifier.
            let staleReceipt = formatUsageReceipt(nilContributor, loadState: .stale("refresh failed"), launchScope: .appDefaultRoot)
            expect(estLine(staleReceipt).hasPrefix("Estimated cost: ≥ $0.02 (sum of known providers;"),
                   "stale receipt retains the qualified total, got \(estLine(staleReceipt))")

            // 9. Per-provider surface unchanged: aggregate count only, no identifiers.
            expect(qualifiedReceipt.contains("Providers: 2 providers"),
                   "provider aggregate line unchanged")
            expect(!qualifiedReceipt.contains("p1") && !qualifiedReceipt.contains("p2"),
                   "no per-provider identifiers leak into the receipt")
        }

        // F3: formatWorkloadAccessibilitySummary names unavailable values explicitly
        print("F3: formatWorkloadAccessibilitySummary")
        do {
            let allPresent = formatWorkloadAccessibilitySummary(
                (name: "ordinary", tokens: 12_600_000, calls: 234, estimatedUsd: 1.23))
            expect(allPresent == "Ordinary, 234 calls, 12,600,000 tokens, Cost $1.23",
                   "all present → '\(allPresent)'")

            let nilCalls = formatWorkloadAccessibilitySummary(
                (name: "unknown", tokens: 730_000, calls: nil, estimatedUsd: nil))
            expect(nilCalls == "Unknown, Calls not recorded, 730,000 tokens, Cost unavailable; not zero",
                   "nil calls+cost → '\(nilCalls)'")

            let nilTokens = formatWorkloadAccessibilitySummary(
                (name: "other", tokens: nil, calls: 5, estimatedUsd: 0.0))
            expect(nilTokens == "Other, 5 calls, Tokens not recorded, Cost $0.00",
                   "nil tokens, known zero cost → '\(nilTokens)'")

            let allNil = formatWorkloadAccessibilitySummary(
                (name: "some-task", tokens: nil, calls: nil, estimatedUsd: nil))
            expect(allNil == "some-task, Calls not recorded, Tokens not recorded, Cost unavailable; not zero",
                   "all nil → '\(allNil)'")

            // Explicit task strings pass through unchanged (B2)
            let explicit = formatWorkloadAccessibilitySummary(
                (name: "dr-smith-followup", tokens: 500, calls: 2, estimatedUsd: 0.05))
            expect(explicit.contains("dr-smith-followup"), "explicit task name passes through")
        }

        // B4: accessibility label for model rows
        print("B4: model row accessibility label")
        do {
            let full = ModelUsage(inputTokens: 1000, outputTokens: 500, cacheReadInputTokens: 200, cacheCreationInputTokens: 100)
            
            let axLabel = formatModelAccessibilityLabel(modelName: "gpt-4", mu: full)
            expect(axLabel.contains("gpt-4") && axLabel.contains("1,800 total"),
                   "accessibility label includes model and total → '\(axLabel)'")
            expect(axLabel.contains("Input 1,000") && axLabel.contains("Output 500"),
                   "accessibility label includes components")
            
            let allNil = ModelUsage(inputTokens: nil, outputTokens: nil, cacheReadInputTokens: nil, cacheCreationInputTokens: nil)
            let nilAxLabel = formatModelAccessibilityLabel(modelName: "claude", mu: allNil)
            // A7 CORRECTION (audit t_d11f2784): an all-nil model's zero total
            // is assumed, not observed — the AX label must name the absence,
            // never announce "0 total". This test previously expected "0 total".
            expect(nilAxLabel == "claude, token components not observed",
                   "all-nil model AX label names absence, not '0 total' → '\(nilAxLabel)'")
            expect(!nilAxLabel.contains("0 total"), "all-nil model AX never claims an observed zero")
            
            // aggregateReasoning helper
            let withReasoning = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"reasoning\":12345}}}"))
            expect(aggregateReasoning(withReasoning) == 12345,
                   "aggregateReasoning: > 0 yields the value → \(aggregateReasoning(withReasoning) ?? -1)")
            
            let zeroReasoning = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"reasoning\":0}}}"))
            expect(aggregateReasoning(zeroReasoning) == nil,
                   "aggregateReasoning: 0 yields nil → \(String(describing: aggregateReasoning(zeroReasoning)))")
            
            let missingReasoning = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"tokens\":1000}}}"))
            expect(aggregateReasoning(missingReasoning) == nil,
                   "aggregateReasoning: missing yields nil → \(String(describing: aggregateReasoning(missingReasoning)))")
        }

        // B5: formatUsageReceipt
        print("B5: usage receipt formatter")
        do {
            let fullRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"2026-09-14T12:00:00Z\",\"todayTotalTokens\":50000," +
                "\"details\":{\"scope\":\"all profiles\",\"coverage\":\"bounded local history\"," +
                "\"dailyAttribution\":\"last 7 days\"," +
                "\"totals\":{\"tokens\":1000000,\"calls\":500,\"estimatedUsd\":2.50}}," +
                "\"providerUsage\":{\"anthropic\":{\"tokens\":500000},\"openai\":{\"tokens\":500000}}}"))
            
            let receipt = formatUsageReceipt(fullRec, loadState: .success, launchScope: .appDefaultRoot)
            expect(receipt.contains("Hermes Usage Summary"), "receipt has header")
            expect(receipt.contains("2026-09-14"), "receipt has snapshot timestamp")
            expect(receipt.contains("all profiles") && receipt.contains("intended, not proven complete"),
                   "receipt has scope with qualifier")
            expect(receipt.contains("bounded local history"), "receipt has coverage")
            expect(receipt.contains("50,000") && receipt.contains("estimated"),
                   "receipt has today's estimate")
            expect(receipt.contains("1,000,000"), "receipt has recorded history")
            expect(receipt.contains("Reported calls: 500"), "receipt has calls")
            expect(receipt.contains("$2.50") && receipt.contains("not invoice reconciliation"),
                   "receipt has cost with qualifier")
            expect(receipt.contains("2 providers"), "receipt has provider count")
            expect(receipt.contains("last 7 days"), "receipt has daily attribution")
            expect(receipt.contains("local Hermes Agent session stores"), "receipt has data source")
            expect(receipt.contains("App version:"), "receipt carries the app's own version (t_b2280a32)")
            expect(!receipt.contains("/Users/") && !receipt.contains("account") && !receipt.contains("stderr"),
                   "receipt excludes sensitive paths/identifiers")
            
            // Verify failure states don't leak diagnostic details (paths, stderr, etc.)
            let pathLikeDiagnostic = "/Users/test/.local/share/hermes/session-store.db"
            let stderrLikeDiagnostic = "error: failed to open /var/log/hermes.log: Permission denied"
            
            let emptyRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true}"))
            
            let noStoresReceipt = formatUsageReceipt(emptyRec, loadState: .noStores(pathLikeDiagnostic), launchScope: .appDefaultRoot)
            expect(noStoresReceipt.contains("no session stores found"), "noStores: status line present")
            expect(!noStoresReceipt.contains("/Users/") && !noStoresReceipt.contains(".db"),
                   "noStores: excludes path details")
            
            let unreadableReceipt = formatUsageReceipt(emptyRec, loadState: .unreadable(stderrLikeDiagnostic), launchScope: .appDefaultRoot)
            expect(unreadableReceipt.contains("could not be read"), "unreadable: status line present")
            expect(!unreadableReceipt.contains("/var/log") && !unreadableReceipt.contains("Permission denied"),
                   "unreadable: excludes stderr details")
            
            let unrecognizedReceipt = formatUsageReceipt(emptyRec, loadState: .unrecognized("unknown format at /tmp/data.json"), launchScope: .appDefaultRoot)
            expect(unrecognizedReceipt.contains("data format not recognized"), "unrecognized: status line present")
            expect(!unrecognizedReceipt.contains("/tmp/") && !unrecognizedReceipt.contains(".json"),
                   "unrecognized: excludes path details")
            
            let failedReceipt = formatUsageReceipt(emptyRec, loadState: .failed("exit code 1, stderr: \(stderrLikeDiagnostic)"), launchScope: .appDefaultRoot)
            expect(failedReceipt.contains("collection failed"), "failed: status line present")
            expect(!failedReceipt.contains("/var/log") && !failedReceipt.contains("Permission denied") && !failedReceipt.contains("stderr"),
                   "failed: excludes stderr and path details")
            
            let staleRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"2026-09-13T10:00:00Z\"}"))
            
            let staleReceipt = formatUsageReceipt(staleRec, loadState: .stale("refresh failed: \(pathLikeDiagnostic)"), launchScope: .appDefaultRoot)
            expect(staleReceipt.contains("showing previous data"), "stale: status line present")
            expect(!staleReceipt.contains("/Users/") && !staleReceipt.contains("test"),
                   "stale: excludes path details")
            
            let noDataRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true}"))
            
            let noDataReceipt = formatUsageReceipt(noDataRec, loadState: .noData, launchScope: .appDefaultRoot)
            expect(noDataReceipt.contains("no local data found"),
                   "no-data state reflected → '\(noDataReceipt.prefix(100))'")
        }

        // B5: stale receipt retains prior snapshot and leaks no diagnostic (model-level)
        print("B5: stale receipt retains prior snapshot and leaks no diagnostic (model-level)")
        do {
            let canaryMarker = "CANARY-XYZ-789"
            let syntheticPath = "/Users/synthetic-abc123/.hermes/session-store.db"
            let failingDiagnostic = "hermes-usage: no Hermes Agent session store found (looked in \(syntheticPath)) — \(canaryMarker)"
            
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(
                        "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                        "\"updatedAt\":\"2026-09-14T08:30:00Z\",\"todayTotalTokens\":42000," +
                        "\"details\":{\"scope\":\"device\",\"coverage\":\"full\",\"dailyAttribution\":\"7-day\"," +
                        "\"totals\":{\"tokens\":150000,\"calls\":300,\"estimatedUsd\":1.25}," +
                        "\"truncated\":false}," +
                        "\"modelUsage\":{\"gpt-4\":{\"inputTokens\":50000,\"outputTokens\":25000,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0}}," +
                        "\"providerUsage\":{\"openai\":{\"estimatedCostUsd\":1.25}}}")), elapsed: 0.05),
                    CollectorOutcome(kind: .failure(failingDiagnostic), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            
            // First refresh: success
            _ = await drainModel(m)
            expect(m.loadState == .success, "first load succeeded")
            expect(m.record?.todayTotalTokens == 42000, "first record has tokens")
            let firstUpdatedAt = m.record?.updatedAt
            expect(firstUpdatedAt != nil, "first record has updatedAt")
            
            // Second refresh: failure
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            
            // Model retains previous record
            expect(m.isStale, "model is stale after failed refresh")
            expect(m.record != nil, "record retained after failure")
            expect(m.record?.todayTotalTokens == 42000, "retained record has original tokens")
            expect(m.record?.updatedAt == firstUpdatedAt, "retained record has original updatedAt")
            
            // Format receipt from stale state
            let receipt = formatUsageReceipt(m.record!, loadState: m.loadState, launchScope: .appDefaultRoot)
            
            // (a) names the stale condition
            expect(receipt.contains("showing previous data"),
                   "stale: receipt names stale condition → '\(receipt)'")
            
            // (b) retains prior snapshot's token values
            expect(receipt.contains("42,000"), "stale: retains token count")
            expect(receipt.contains("150,000"), "stale: retains total tokens")
            expect(receipt.contains("Reported calls: 300"), "stale: retains call count")
            
            // (c) keeps SNAPSHOT timestamp, not current time
            expect(receipt.contains("2026-09-14"), "stale: retains snapshot date")
            expect(!receipt.contains("now") && !receipt.contains("current time"),
                   "stale: does not substitute current time")
            
            // (d) diagnostic, path, canary appear NOWHERE
            expect(!receipt.contains(syntheticPath),
                   "stale: excludes synthetic path → path=\(syntheticPath)")
            expect(!receipt.contains(canaryMarker),
                   "stale: excludes canary marker → canary=\(canaryMarker)")
            expect(!receipt.contains("looked in"), "stale: excludes diagnostic phrasing")
            expect(!receipt.contains("synthetic-abc123"), "stale: excludes path components")
        }

        // ---- B6: Account quota snapshots ----
        print("B6: AccountSnapshot Codable — full record decodes")
        do {
            let json = """
            {"id":"hermes","name":"Hermes Agent","schemaVersion":1,"hasLocalStats":true,
             "accounts":[{"schemaVersion":1,"provider":"nous","scope":"platform","accountSelection":"auto",
               "fetchedAt":1726400000,"expiresAt":1726400600,"source":"hermes-quota-plugin",
               "plan":"pro","windows":[{"label":"5h window","usedPercent":45.2,"remainingPercent":54.8,"resetAt":1726418000}],
               "available":true,"status":"observed","accessStatus":"allowed","remainingUsd":12.50,"currency":"USD"}]}
            """
            let rec = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(json))
            expect(rec?.accounts?.count == 1, "one account snapshot decoded")
            let snap = rec?.accounts?.first
            expect(snap?.provider == "nous", "provider = nous")
            expect(snap?.scope == "platform", "scope = platform")
            expect(snap?.windows.count == 1, "one window")
            expect(snap?.windows.first?.label == "5h window", "window label")
            expect(snap?.windows.first?.usedPercent == 45.2, "usedPercent = 45.2")
            expect(snap?.windows.first?.remainingPercent == 54.8, "remainingPercent = 54.8")
            expect(snap?.remainingUsd == 12.50, "remainingUsd = 12.50")
            expect(snap?.currency == "USD", "currency = USD")
            expect(snap?.available == true, "available = true")
            expect(snap?.accessStatus == "allowed", "accessStatus = allowed")
        }

        print("B6: AccountSnapshot Codable — nil accounts (older collector)")
        do {
            let json = """
            {"id":"hermes","name":"Hermes Agent","schemaVersion":1,"hasLocalStats":true}
            """
            let rec = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(json))
            expect(rec?.accounts == nil, "nil accounts when field absent")
        }

        print("B6: AccountSnapshot Codable — empty array (no snapshots)")
        do {
            let json = """
            {"id":"hermes","name":"Hermes Agent","schemaVersion":1,"hasLocalStats":true,"accounts":[]}
            """
            let rec = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(json))
            expect(rec?.accounts?.isEmpty == true, "empty array decodes as empty")
        }

        print("B6: AccountSnapshot Codable — forward-compatible (extra keys tolerated)")
        do {
            let json = """
            {"id":"hermes","name":"Hermes Agent","schemaVersion":1,"hasLocalStats":true,
             "accounts":[{"schemaVersion":1,"provider":"anthropic","scope":"platform","accountSelection":"auto",
               "fetchedAt":1726400000,"expiresAt":1726400600,"source":"hermes-quota-plugin",
               "plan":"pro","windows":[],"available":true,"status":"observed","accessStatus":"allowed",
               "futureField":{"x":1}}]}
            """
            let rec = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(json))
            expect(rec?.accounts?.count == 1, "forward-compatible snapshot decoded")
        }

        print("B6: AccountSnapshot Codable — multiple providers")
        do {
            let json = """
            {"id":"hermes","name":"Hermes Agent","schemaVersion":1,"hasLocalStats":true,
             "accounts":[
               {"schemaVersion":1,"provider":"openai-codex","scope":"platform","accountSelection":"auto",
                 "fetchedAt":1726400000,"expiresAt":1726400600,"source":"hermes-quota-plugin",
                 "plan":"pro","windows":[{"label":"5h","usedPercent":10,"remainingPercent":90,"resetAt":1726418000}],
                 "available":true,"status":"observed","accessStatus":"unknown"},
               {"schemaVersion":1,"provider":"anthropic","scope":"platform","accountSelection":"auto",
                 "fetchedAt":1726400000,"expiresAt":1726400600,"source":"hermes-quota-plugin",
                 "plan":"pro","windows":[],"available":false,"status":"unavailable","accessStatus":"unknown"},
               {"schemaVersion":1,"provider":"nous","scope":"platform","accountSelection":"auto",
                 "fetchedAt":1726400000,"expiresAt":1726400600,"source":"hermes-quota-plugin",
                 "plan":"pro","windows":[{"label":"daily","usedPercent":75,"remainingPercent":25,"resetAt":null}],
                 "available":true,"status":"observed","accessStatus":"denied","remainingUsd":null,"currency":"USD"}
             ]}
            """
            let rec = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(json))
            expect(rec?.accounts?.count == 3, "three provider snapshots decoded")
            let denied = rec?.accounts?.first(where: { $0.accessStatus == "denied" })
            expect(denied?.provider == "nous", "denied provider is nous")
            expect(denied?.remainingUsd == nil, "nous denied: remainingUsd nil")
            let codex = rec?.accounts?.first(where: { $0.provider == "openai-codex" })
            expect(codex?.windows.first?.resetAt != nil, "codex window has resetAt")
        }

        print("B6: isSnapshotFresh — fresh snapshot")
        do {
            let now = Date(timeIntervalSince1970: 1726400300)  // 300s after fetch, 300s before expiry
            let snap = AccountSnapshot(schemaVersion: 1, provider: "nous", scope: "platform",
                accountSelection: "auto", fetchedAt: 1726400000, expiresAt: 1726400600,
                source: "test", plan: "pro", windows: [], available: true,
                status: "observed", accessStatus: "allowed", remainingUsd: nil, currency: nil)
            expect(isSnapshotFresh(snap, now: now) == true, "snapshot fresh when within TTL")
        }

        print("B6: isSnapshotFresh — expired snapshot")
        do {
            let now = Date(timeIntervalSince1970: 1726400700)  // 100s past expiry
            let snap = AccountSnapshot(schemaVersion: 1, provider: "nous", scope: "platform",
                accountSelection: "auto", fetchedAt: 1726400000, expiresAt: 1726400600,
                source: "test", plan: "pro", windows: [], available: true,
                status: "observed", accessStatus: "allowed", remainingUsd: nil, currency: nil)
            expect(isSnapshotFresh(snap, now: now) == false, "snapshot expired when past TTL")
        }

        print("B6: isSnapshotFresh — exactly at expiry boundary")
        do {
            let now = Date(timeIntervalSince1970: 1726400600)  // exactly at expiresAt
            let snap = AccountSnapshot(schemaVersion: 1, provider: "anthropic", scope: "platform",
                accountSelection: "auto", fetchedAt: 1726400000, expiresAt: 1726400600,
                source: "test", plan: "pro", windows: [], available: true,
                status: "observed", accessStatus: "unknown", remainingUsd: nil, currency: nil)
            expect(isSnapshotFresh(snap, now: now) == false, "snapshot expired at exact boundary (nowEpoch < expiresAt, not <=)")
        }

        print("B6: snapshotFreshness — returns correct labels")
        do {
            let freshNow = Date(timeIntervalSince1970: 1726400100)  // 500s remaining (>5min)
            let snap = AccountSnapshot(schemaVersion: 1, provider: "nous", scope: "platform",
                accountSelection: "auto", fetchedAt: 1726400000, expiresAt: 1726400600,
                source: "test", plan: "pro", windows: [], available: true,
                status: "observed", accessStatus: "allowed", remainingUsd: nil, currency: nil)
            expect(snapshotFreshness(snap, now: freshNow) == "fresh", "fresh when >5min remaining, got \(snapshotFreshness(snap, now: freshNow))")

            let soonNow = Date(timeIntervalSince1970: 1726400420)  // 180s remaining (<5min)
            let soonResult = snapshotFreshness(snap, now: soonNow)
            expect(soonResult == "3m", "<5min → '3m', got \(soonResult)")

            let almostNow = Date(timeIntervalSince1970: 1726400580)  // 20s remaining
            let almostResult = snapshotFreshness(snap, now: almostNow)
            expect(almostResult == "<1m", "<1min → '<1m', got \(almostResult)")

            let expiredNow = Date(timeIntervalSince1970: 1726400700)
            expect(snapshotFreshness(snap, now: expiredNow) == "expired", "expired when past TTL")
        }

        print("B6: formatResetTime — relative labels")
        do {
            let now = Date(timeIntervalSince1970: 1726400000)
            expect(formatResetTime(1726400300, now: now) == "in 5m", "5min → 'in 5m'")
            expect(formatResetTime(1726400030, now: now) == "<1m", "<1min → '<1m'")
            expect(formatResetTime(1726407200, now: now) == "in 2h", "2h → 'in 2h'")
            expect(formatResetTime(1726572800, now: now) == "in 2d", "2d → 'in 2d'")
            expect(formatResetTime(nil, now: now) == "Reset time unavailable", "nil → Reset time unavailable")
            expect(formatResetTime(1726399900, now: now) == "reset passed", "past reset → 'reset passed'")
        }

        print("B6: isWindowResetPassed — detects expired windows")
        do {
            // Window with resetAt in the future
            let futureWindow = AccountWindow(label: "5h", usedPercent: 50, remainingPercent: 50, resetAt: 1726400600)
            let now = Date(timeIntervalSince1970: 1726400000)
            expect(isWindowResetPassed(futureWindow, now: now) == false, "future reset → not passed")

            // Window with resetAt in the past
            let pastWindow = AccountWindow(label: "5h", usedPercent: 75, remainingPercent: 25, resetAt: 1726400000)
            let laterNow = Date(timeIntervalSince1970: 1726400600)
            expect(isWindowResetPassed(pastWindow, now: laterNow) == true, "past reset → passed")

            // Window with nil resetAt
            let nilWindow = AccountWindow(label: "daily", usedPercent: 60, remainingPercent: 40, resetAt: nil)
            expect(isWindowResetPassed(nilWindow, now: laterNow) == false, "nil reset → not passed")

            // Window exactly at resetAt boundary
            let exactWindow = AccountWindow(label: "5h", usedPercent: 80, remainingPercent: 20, resetAt: 1726400000)
            let exactNow = Date(timeIntervalSince1970: 1726400000)
            expect(isWindowResetPassed(exactWindow, now: exactNow) == true, "exact boundary → passed (>= not >)")
        }

        print("B6: window crossing resetAt without recollection — stale percentage not shown")
        do {
            // Simulate a window that was valid at collection but crosses resetAt while popover is open
            let collectionTime = Date(timeIntervalSince1970: 1726400000)
            let window = AccountWindow(label: "5h", usedPercent: 75.5, remainingPercent: 24.5, resetAt: 1726400300)

            // Before reset: should show percentage
            expect(isWindowResetPassed(window, now: collectionTime) == false, "before reset: not passed")
            expect(formatResetTime(window.resetAt, now: collectionTime) == "in 5m", "before reset: 'in 5m'")

            // After reset (no recollection, same decoded copy): should NOT show stale 24.5%
            let postResetTime = Date(timeIntervalSince1970: 1726400600)
            expect(isWindowResetPassed(window, now: postResetTime) == true, "after reset: passed")
            expect(formatResetTime(window.resetAt, now: postResetTime) == "reset passed", "after reset: 'reset passed'")
            // The UI rendering logic checks isWindowResetPassed and shows "reset passed — awaiting re-observation"
            // instead of formatPercent(window.remainingPercent), preventing stale allowance display
        }

        print("B6: accountWindowAnnouncement — AX strings for all three branches (t_d5fa34be)")
        do {
            let now = Date(timeIntervalSince1970: 1726400000)

            // Branch 1: crossed reset (isWindowResetPassed true) — percentage must be absent
            let crossedWindow = AccountWindow(label: "5h", usedPercent: 75.5, remainingPercent: 24.5, resetAt: 1726400300)
            let postResetNow = Date(timeIntervalSince1970: 1726400600)
            let crossed = accountWindowAnnouncement(crossedWindow, now: postResetNow)
            expect(crossed == "5h reset passed, awaiting re-observation", "crossed reset → '<label> reset passed, awaiting re-observation'")
            expect(!crossed.contains("24.5%"), "crossed reset → no stale percentage in AX announcement")
            expect(!crossed.contains("%"), "crossed reset → no '%' anywhere in AX announcement")

            // Branch 2: nil resetAt — percentage present, reset time unavailable
            let nilWindow = AccountWindow(label: "daily", usedPercent: 60, remainingPercent: 40, resetAt: nil)
            let nilMsg = accountWindowAnnouncement(nilWindow, now: now)
            expect(nilMsg == "daily 40% remaining, reset time unavailable", "nil resetAt → '<label> N% remaining, reset time unavailable'")

            // Branch 3: normal in-window — percentage plus relative reset time
            let normalWindow = AccountWindow(label: "weekly", usedPercent: 62.3, remainingPercent: 37.7, resetAt: 1726400300)
            let normalMsg = accountWindowAnnouncement(normalWindow, now: now)
            expect(normalMsg == "weekly 37.7% remaining, resets in 5m", "normal → '<label> N% remaining, resets <formatResetTime>'")

            // Same window flips branch as `now` crosses resetAt — no stale % once passed
            expect(accountWindowAnnouncement(crossedWindow, now: now) == "5h 24.5% remaining, resets in 5m",
                "same window pre-reset announces percentage")
            expect(accountWindowAnnouncement(crossedWindow, now: postResetNow) == "5h reset passed, awaiting re-observation",
                "same window post-reset drops percentage")
        }

        print("B6: formatPercent — integer and decimal formatting")
        do {
            expect(formatPercent(0) == "0%", "0 → '0%'")
            expect(formatPercent(100) == "100%", "100 → '100%'")
            expect(formatPercent(45.0) == "45%", "45.0 → '45%' (integer)")
            expect(formatPercent(45.2) == "45.2%", "45.2 → '45.2%'")
            expect(formatPercent(99.9) == "99.9%", "99.9 → '99.9%'")
        }

        print("B6: accountProviderLabel — known providers")
        do {
            expect(accountProviderLabel("openai-codex") == "Codex", "openai-codex → Codex")
            expect(accountProviderLabel("anthropic") == "Anthropic", "anthropic → Anthropic")
            expect(accountProviderLabel("nous") == "Nous", "nous → Nous")
            expect(accountProviderLabel("openrouter") == "OpenRouter", "openrouter → OpenRouter")
            expect(accountProviderLabel("custom-provider") == "custom-provider", "unknown passes through")
        }

        print("B6: formatAccessStatus — all statuses")
        do {
            expect(formatAccessStatus("allowed", provider: "nous") == "Allowed", "allowed → Allowed")
            expect(formatAccessStatus("denied", provider: "nous") == "Access denied", "denied → Access denied")
            expect(formatAccessStatus("member-cap-exceeded", provider: "nous") == "Member cap exceeded", "member-cap-exceeded → Member cap exceeded")
            expect(formatAccessStatus("unknown", provider: "openai-codex") == "—", "unknown → em dash")
            expect(formatAccessStatus("something-new", provider: "anthropic") == "—", "unknown status → em dash")
        }

        print("B6: hasAccessRestriction — only denied/member-cap-exceeded")
        do {
            func makeSnap(access: String) -> AccountSnapshot {
                AccountSnapshot(schemaVersion: 1, provider: "nous", scope: "platform",
                    accountSelection: "auto", fetchedAt: 0, expiresAt: 600,
                    source: "test", plan: "pro", windows: [], available: true,
                    status: "observed", accessStatus: access, remainingUsd: nil, currency: nil)
            }
            expect(hasAccessRestriction(makeSnap(access: "denied")) == true, "denied → true")
            expect(hasAccessRestriction(makeSnap(access: "member-cap-exceeded")) == true, "member-cap-exceeded → true")
            expect(hasAccessRestriction(makeSnap(access: "allowed")) == false, "allowed → false")
            expect(hasAccessRestriction(makeSnap(access: "unknown")) == false, "unknown → false")
        }

        print("B6: accounts-only record lifecycle — hasLocalStats=false with accounts")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(
                        "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                        "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"platform\",\"accountSelection\":\"auto\"," +
                        "\"fetchedAt\":1726400000,\"expiresAt\":1726400600,\"source\":\"test\"," +
                        "\"plan\":\"pro\",\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\"}]}")),
                    elapsed: 0.05)
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .noData, "accounts-only → .noData (no local stats)")
            expect(m.record?.accounts?.count == 1, "accounts decodable even in noData")
            expect(m.record?.accounts?.first?.provider == "nous", "nous account present")
        }

        print("B6: stale record retains accounts snapshots")
        do {
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(
                        "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                        "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"anthropic\",\"scope\":\"platform\",\"accountSelection\":\"auto\"," +
                        "\"fetchedAt\":1726400000,\"expiresAt\":1726400600,\"source\":\"test\"," +
                        "\"plan\":\"pro\",\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"unknown\"}]}")),
                    elapsed: 0.05),
                    CollectorOutcome(kind: .failure("timeout"), elapsed: 0.05),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.loadState == .success, "first load succeeds")
            await MainActor.run { m.refresh() }
            _ = await drainModel(m)
            expect(m.isStale, "stale after failed refresh")
            expect(m.record?.accounts?.count == 1, "accounts retained in stale record")
            expect(m.record?.accounts?.first?.provider == "anthropic", "retained account is anthropic")
        }

        print("B6: TTL constant matches collector")
        expect(accountQuotaTTL == 600, "accountQuotaTTL = 600s (matches quota_io.py)")

        // ---- Accuracy slice 1 (audit t_d11f2784): A1, A5, A6, A7 ----
        // Every test below asserts at the VALUE level and each would fail on
        // the pre-fix revision of HermesUsage.swift.

        print("A6: equal-cost provider-key collision sums additive buckets (0.01 + 0.01)")
        do {
            // Producer-shaped collision: two distinct detail keys sharing their
            // first 32 characters (add_group keeps 64, providerUsage keeps 32).
            let longA = String(repeating: "a", count: 40) + "-first"
            let longB = String(repeating: "a", count: 40) + "-second"
            let prefix = String(repeating: "a", count: 32)
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"\(prefix)\":{\"tokens\":2000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{" +
                "\"\(longA)\":{\"tokens\":1000,\"estimatedUsd\":0.01}," +
                "\"\(longB)\":{\"tokens\":1000,\"estimatedUsd\":0.01}" +
                "}}}"
            ))
            // Pre-fix: resolver kept ONE bucket → 0.01 (undercount).
            let cost = resolveProviderCost(rec: rec, providerName: prefix, legacyCost: 0.0)
            expect(cost == 0.02, "long-name collision: merged cost sums to 0.02, got \(cost.map { String($0) } ?? "nil")")
        }

        print("A6: three-way collision and nil constituent")
        do {
            let longA = String(repeating: "b", count: 40) + "-1"
            let longB = String(repeating: "b", count: 40) + "-2"
            let longC = String(repeating: "b", count: 40) + "-3"
            let prefix = String(repeating: "b", count: 32)
            let threeWay = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"\(prefix)\":{\"tokens\":3000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{" +
                "\"\(longA)\":{\"estimatedUsd\":0.01}," +
                "\"\(longB)\":{\"estimatedUsd\":0.02}," +
                "\"\(longC)\":{\"estimatedUsd\":0.03}," +
                "}}}"
            ))
            // t_ee403c54: EXACT equality is deliberate. resolveProviderCost
            // folds colliding buckets in sorted-key order, so the sum is the
            // same left-to-right accumulation in every process: (0.01+0.02)
            // +0.03. Before the fold order was deterministic, Dictionary
            // iteration order — randomized per process by the hash seed —
            // sometimes paired the buckets as (0.02+0.03)+0.01, which is
            // 0.060000000000000005, and this == failed on 2 of 6 runs.
            // Do NOT add a tolerance: a band here would re-admit exactly
            // that nondeterminism as "passing".
            let c3 = resolveProviderCost(rec: threeWay, providerName: prefix, legacyCost: 0.0)
            expect(c3 == 0.06, "three-way collision: deterministic sorted-key fold (0.01+0.02)+0.03 → exactly 0.06, got \(c3.map { String($0) } ?? "nil")")

            let withNil = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"\(prefix)\":{\"tokens\":3000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{" +
                "\"\(longA)\":{\"estimatedUsd\":0.01}," +
                "\"\(longB)\":{\"estimatedUsd\":null}" +
                "}}}"
            ))
            let cn = resolveProviderCost(rec: withNil, providerName: prefix, legacyCost: 0.0)
            expect(cn == nil, "nil constituent → merged cost unknown (nil), got \(cn.map { String($0) } ?? "nil")")
        }

        // t_ee403c54: the deterministic fold must still handle a nil
        // constituent that SORTS FIRST — unknown-before-known exercises the
        // Double?? merge branch the three-way case never touches.
        do {
            let dNil = String(repeating: "d", count: 40) + "-1"
            let dTwo = String(repeating: "d", count: 40) + "-2"
            let dThree = String(repeating: "d", count: 40) + "-3"
            let dPrefix = String(repeating: "d", count: 32)
            let nilFirst = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"\(dPrefix)\":{\"tokens\":3000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"providers\":{" +
                "\"\(dNil)\":{\"estimatedUsd\":null}," +
                "\"\(dTwo)\":{\"estimatedUsd\":0.02}," +
                "\"\(dThree)\":{\"estimatedUsd\":0.03}" +
                "}}}"
            ))
            let cnf = resolveProviderCost(rec: nilFirst, providerName: dPrefix, legacyCost: 0.0)
            expect(cnf == nil, "nil constituent sorted first still poisons the merged cost, got \(cnf.map { String($0) } ?? "nil")")
        }

        // t_f0026ac1 (ui-consultant strengthening): the deterministic fold
        // orders the ORIGINAL detail keys, so its result must not depend on
        // the textual key order of the JSON payload either. The variants
        // below pin that input-order independence directly: same three
        // colliding keys, same value per key, only the JSON order changes.
        // Every assertion is exact (==) — a tolerance would re-admit the
        // per-process hash-order nondeterminism the fold removed.
        print("A6: three-way collision — input-order independence (JSON key orders rotated and reversed)")
        do {
            let b1 = String(repeating: "b", count: 40) + "-1"  // 0.01
            let b2 = String(repeating: "b", count: 40) + "-2"  // 0.02
            let b3 = String(repeating: "b", count: 40) + "-3"  // 0.03
            let prefix = String(repeating: "b", count: 32)
            func threeWayPayload(_ order: [(key: String, value: String)]) -> Data {
                jsonData("{\"providerUsage\":{\"\(prefix)\":{\"tokens\":3000,\"estimatedCostUsd\":0.0}},"
                    + "\"details\":{\"providers\":{"
                    + order.map { "\"\($0.key)\":{\"estimatedUsd\":\($0.value)}" }.joined(separator: ",")
                    + "}}}")
            }
            // Rotated textual order: -2, -3, -1.
            let rotated = try! JSONDecoder().decode(UsageRecord.self, from: threeWayPayload([
                (key: b2, value: "0.02"), (key: b3, value: "0.03"), (key: b1, value: "0.01"),
            ]))
            let cRotated = resolveProviderCost(rec: rotated, providerName: prefix, legacyCost: 0.0)
            expect(cRotated == 0.06, "three-way collision, JSON order (-2,-3,-1): same exact 0.06 as the canonical order, got \(cRotated.map { String($0) } ?? "nil")")

            // Reversed textual order: -3, -2, -1.
            let reversed = try! JSONDecoder().decode(UsageRecord.self, from: threeWayPayload([
                (key: b3, value: "0.03"), (key: b2, value: "0.02"), (key: b1, value: "0.01"),
            ]))
            let cReversed = resolveProviderCost(rec: reversed, providerName: prefix, legacyCost: 0.0)
            expect(cReversed == 0.06, "three-way collision, JSON order (-3,-2,-1): same exact 0.06 as the canonical order, got \(cReversed.map { String($0) } ?? "nil")")
        }

        // t_f0026ac1: pin BOTH nil-position directions. The sorted-first
        // case is pinned above (d…-1 nil); this is the sorted-LAST case.
        // The nil key also appears FIRST in the JSON text while sorting
        // last, so the fixture simultaneously rules out any reliance on
        // textual order for the nil-propagation branch.
        print("A6: nil constituent sorting LAST (after known buckets) poisons the merged cost")
        do {
            let dOne = String(repeating: "d", count: 40) + "-1"  // 0.02
            let dTwo = String(repeating: "d", count: 40) + "-2"  // 0.03
            let dNilLast = String(repeating: "d", count: 40) + "-9"  // nil, sorts after -1 and -2
            let dPrefixLast = String(repeating: "d", count: 32)
            // Control: the same two known buckets WITHOUT the nil merge to
            // exactly 0.05, so the nil below is the only possible cause.
            let knownOnly = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"\(dPrefixLast)\":{\"tokens\":3000,\"estimatedCostUsd\":0.0}},"
                + "\"details\":{\"providers\":{"
                + "\"\(dOne)\":{\"estimatedUsd\":0.02},"
                + "\"\(dTwo)\":{\"estimatedUsd\":0.03}"
                + "}}}"
            ))
            let cKnown = resolveProviderCost(rec: knownOnly, providerName: dPrefixLast, legacyCost: 0.0)
            expect(cKnown == 0.05, "known-only control: 0.02+0.03 → exactly 0.05, got \(cKnown.map { String($0) } ?? "nil")")

            let nilLast = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"\(dPrefixLast)\":{\"tokens\":3000,\"estimatedCostUsd\":0.0}},"
                + "\"details\":{\"providers\":{"
                + "\"\(dNilLast)\":{\"estimatedUsd\":null},"
                + "\"\(dTwo)\":{\"estimatedUsd\":0.03},"
                + "\"\(dOne)\":{\"estimatedUsd\":0.02}"
                + "}}}"
            ))
            let cNilLast = resolveProviderCost(rec: nilLast, providerName: dPrefixLast, legacyCost: 0.0)
            expect(cNilLast == nil, "nil constituent sorted last (JSON text order first) still poisons the merged cost, got \(cNilLast.map { String($0) } ?? "nil")")
        }

        // t_f0026ac1: four colliding buckets — the association order now
        // varies across three merges instead of a single pair. Sorted-key
        // fold is (((0.01+0.02)+0.03)+0.06) → exactly 0.12; a different
        // association, e.g. ((0.01+0.06)+0.02)+0.03, yields
        // 0.12000000000000001 — so the exact == is load-bearing.
        print("A6: four-way collision — variable association order beyond a single pair")
        do {
            let e1 = String(repeating: "e", count: 40) + "-1"  // 0.01
            let e2 = String(repeating: "e", count: 40) + "-2"  // 0.02
            let e3 = String(repeating: "e", count: 40) + "-3"  // 0.03
            let e4 = String(repeating: "e", count: 40) + "-4"  // 0.06
            let ePrefix = String(repeating: "e", count: 32)
            // Textual order deliberately scrambled: -3, -1, -4, -2.
            let fourWay = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"\(ePrefix)\":{\"tokens\":4000,\"estimatedCostUsd\":0.0}},"
                + "\"details\":{\"providers\":{"
                + "\"\(e3)\":{\"estimatedUsd\":0.03},"
                + "\"\(e1)\":{\"estimatedUsd\":0.01},"
                + "\"\(e4)\":{\"estimatedUsd\":0.06},"
                + "\"\(e2)\":{\"estimatedUsd\":0.02}"
                + "}}}"
            ))
            let c4 = resolveProviderCost(rec: fourWay, providerName: ePrefix, legacyCost: 0.0)
            expect(c4 == 0.12, "four-way collision: deterministic sorted-key fold ((0.01+0.02)+0.03)+0.06 → exactly 0.12, got \(c4.map { String($0) } ?? "nil")")
        }

        print("A6: collision sum capped at upstream's 1e12 accumulation limit")
        do {
            let longA = String(repeating: "c", count: 40) + "-1"
            let longB = String(repeating: "c", count: 40) + "-2"
            let prefix = String(repeating: "c", count: 32)
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"details\":{\"providers\":{" +
                "\"\(longA)\":{\"estimatedUsd\":9.0e11}," +
                "\"\(longB)\":{\"estimatedUsd\":9.0e11}" +
                "}}}"
            ))
            let cost = resolveProviderCost(rec: rec, providerName: prefix, legacyCost: nil)
            expect(cost == 1e12, "collision sum respects upstream min(1e12, ...) cap, got \(cost.map { String($0) } ?? "nil")")
        }

        print("A7/#21: all-nil record never renders an observed zero (production display helpers)")
        do {
            // Identity-valid envelope with NO numeric fields — drives production
            // view display helpers directly (#21).
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true}"
            ))
            let todayCell = todayTokensCellDisplay(rec)
            expect(todayCell.value == "—", "nil todayTotalTokens → '—', got '\(todayCell.value)'")
            expect(todayCell.help.contains("not zero"), "nil todayTotalTokens help clarifies not zero")

            let totalsCell = totalsTokensDisplay(rec)
            expect(totalsCell.value == "—", "all-nil record: totals chip shows '—', got '\(totalsCell.value)'")

            // All-nil modelUsage values also must not enable the fallback.
            let recWithNilModels = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{\"ghost\":{\"inputTokens\":null,\"outputTokens\":null," +
                "\"cacheReadInputTokens\":null,\"cacheCreationInputTokens\":null}}}"
            ))
            let ghostTotals = totalsTokensDisplay(recWithNilModels)
            expect(ghostTotals.value == "—", "all-nil ModelUsage does not masquerade as an observed zero total, got '\(ghostTotals.value)'")

            // Provider tokens: nil stays "—".
            let ghostProvider = ProviderUsage(tokens: nil, subscriptionTokens: nil, estimatedCostUsd: nil)
            let providerCell = providerTokensDisplay(ghostProvider)
            expect(providerCell.value == "—", "nil provider tokens → '—', got '\(providerCell.value)'")
            expect(providerCell.help.contains("not zero"), "nil provider tokens help clarifies not zero")
        }

        print("A7: genuine zero is preserved as zero (nil-vs-zero duality intact)")
        do {
            let recZeroToday = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":0}"
            ))
            expect(todayTokensCellDisplay(recZeroToday).value == "0", "observed zero today tokens render '0'")
            let observedModel = ModelUsage(inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0, cacheCreationInputTokens: 0)
            expect(observedModel.hasAnyComponent && observedModel.hasAllComponents, "all-zero ModelUsage counts as completely observed")
            let ax = formatModelAccessibilityLabel(modelName: "m", mu: observedModel)
            expect(ax.contains("0 total"), "observed all-zero model still announces its measured 0 → '\(ax)'")
            let recZeroTotal = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"tokens\":0}}}"
            ))
            expect(totalsTokensDisplay(recZeroTotal).value == "0", "observed zero total renders '0'")
        }

        // A7/#17/#46: all-nil and partially observed model row helpers (no early return on failure).
        do {
            let fixture = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{\"Synthetic absent model\":{}}," +
                "\"details\":{\"scope\":\"PAYLOAD_SCOPE_CANARY\",\"coverage\":\"bounded local history\",\"truncated\":false,\"totals\":{}}," +
                "\"accounts\":[]}"
            ))
            if let mu = fixture.modelUsage?["Synthetic absent model"] {
                expect(!mu.hasAnyComponent, "all-nil model is recognized as unobserved at the row boundary")

                let recordedTotal = mu.totalTokens
                expect(recordedTotal == 0, "all-nil recorded total is the assumed zero (input to the row helpers)")

                let totalText = modelRowTotalText(recordedTotal: recordedTotal, mu: mu)
                expect(totalText == "—", "all-nil model row total renders '—', got '\(totalText)'")
                let totalHelp = modelRowTotalHelp(recordedTotal: recordedTotal, mu: mu)
                expect(!totalHelp.contains("0 tokens"), "all-nil model row help carries no '0 tokens', got '\(totalHelp)'")
                expect(totalHelp == "Token components not observed", "all-nil model row help names the absence")

                let ax = formatModelAccessibilityLabel(modelName: "Synthetic absent model", mu: mu)
                expect(ax == "Synthetic absent model, token components not observed", "AXValue unchanged by the row fix")
            } else {
                // #17: never return from main() before exit status computation!
                expect(false, "fixture decodes with all-nil Synthetic absent model")
            }

            // Preserved behavior 1: real observed zero stays numeric.
            let observedZero = ModelUsage(inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0, cacheCreationInputTokens: 0)
            expect(modelRowTotalText(recordedTotal: 0, mu: observedZero) == "0",
                   "observed all-zero model row total stays '0'")
            expect(modelRowTotalHelp(recordedTotal: 0, mu: observedZero) == "0 tokens",
                   "observed all-zero model row help stays '0 tokens'")
            expect(modelComponentDisplay(0) == "0", "observed zero component displays '0'")

            // #46: partially observed model renders "—" for missing components,
            // qualifies total with "≥", and announces unavailable components (never 0).
            let partial = ModelUsage(inputTokens: 1500, outputTokens: nil, cacheReadInputTokens: nil, cacheCreationInputTokens: nil)
            expect(partial.hasAnyComponent && partial.isPartiallyObserved, "partial model recognized as partially observed")
            expect(modelRowTotalText(recordedTotal: 1500, mu: partial) == "≥ 1.5k",
                   "#46: partially observed model qualifies total as '≥ 1.5k', got '\(modelRowTotalText(recordedTotal: 1500, mu: partial))'")
            expect(modelRowTotalHelp(recordedTotal: 1500, mu: partial).contains("At least 1,500 tokens"),
                   "#46: partially observed model help qualifies total")
            expect(modelComponentDisplay(partial.inputTokens) == "1,500", "present component formatted")
            expect(modelComponentDisplay(partial.outputTokens) == "—", "#46: missing component displays '—', not '0'")
            let partialAx = formatModelAccessibilityLabel(modelName: "partial-m", mu: partial)
            expect(partialAx == "partial-m, at least 1,500 total (partial components). Input 1,500, Output unavailable, Cache read unavailable, Cache write unavailable",
                   "#46: partial model AX announces unavailable components, got '\(partialAx)'")

            // Fallback totalsTokensDisplay also qualifies when a model is partially observed.
            let partialFallbackRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{\"m\":{\"inputTokens\":18}}}"
            ))
            let pf = totalsTokensDisplay(partialFallbackRec)
            expect(pf.value == "≥ 18" && pf.isPartial, "#46: fallback totals qualifies partial model sum, got '\(pf.value)'")

            // Preserved behavior 3: row without a ModelUsage entry at all
            // (mu == nil) keeps the legacy numeric path.
            expect(modelRowTotalText(recordedTotal: 42, mu: nil) == "42", "mu==nil row keeps numeric total")
        }

        print("A5/#21: quota-only record reaches accountsSection via production routing helper")
        do {
            let future = Int(Date().timeIntervalSince1970) + 3600
            let fetched = Int(Date().timeIntervalSince1970)
            let quotaOnlyJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"anthropic\",\"scope\":\"account\"," +
                "\"accountSelection\":\"Hermes-resolved credential; may differ from this conversation; not a pool total\"," +
                "\"fetchedAt\":\(fetched),\"expiresAt\":\(future),\"source\":\"claude-code\"," +
                "\"plan\":\"pro\",\"windows\":[{\"label\":\"5h\",\"usedPercent\":40.0,\"remainingPercent\":60.0,\"resetAt\":\(future)}]," +
                "\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\"}]}"
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(quotaOnlyJSON))
            let accounts = rec.accounts ?? []
            // #21: drives the REAL production routing predicate consumed by ContentView.mainContent.
            expect(shouldShowAccountsSection(loadState: .noData, record: rec, accounts: accounts),
                   "production routing shows accountsSection for quota-only .noData")
            expect(!shouldShowAccountsSection(loadState: .noData, record: rec, accounts: []),
                   "production routing hides accountsSection for .noData with no accounts")
            expect(shouldShowAccountsSection(loadState: .unreadable("err"), record: nil, accounts: accounts),
                   "#8: production routing shows accountsSection alongside .unreadable when accounts exist")
            expect(!shouldShowAccountsSection(loadState: .unreadable("err"), record: nil, accounts: []),
                   "production routing hides accountsSection for .unreadable with no accounts")
            let snap = accounts.first!
            expect(isSnapshotFresh(snap), "quota-only account snapshot is fresh")
            expect(snap.available && !snap.windows.isEmpty, "account carries an observable 5h window")
            expect(snap.windows.first?.remainingPercent == 60.0, "remainingPercent preserved at 60.0")
        }

        print("A1/#15: scope label is measured from launch environment and matches collector empty-string semantics")
        do {
            expect(captureLaunchScope(environment: [:]) == .appDefaultRoot,
                   "absent HERMES_HOME → appDefaultRoot")
            expect(captureLaunchScope(environment: ["HERMES_HOME": ""]) == .appDefaultRoot,
                   "#15: empty-string HERMES_HOME matches collector fallback → appDefaultRoot")
            expect(captureLaunchScope(environment: ["HERMES_HOME": "   "]) == .inheritedHermesHome,
                   "#15: nonempty whitespace HERMES_HOME is NOT trimmed → inheritedHermesHome")
            expect(captureLaunchScope(environment: ["HERMES_HOME": "/Users/x/.hermes/profiles/turing"]) == .inheritedHermesHome,
                   "profile-scoped HERMES_HOME → inheritedHermesHome")
            let defaultLabel = scopeDescription(launchScope: .appDefaultRoot)
            let inheritedLabel = scopeDescription(launchScope: .inheritedHermesHome)
            expect(defaultLabel != inheritedLabel, "scope labels differ between default and inherited roots")
            expect(defaultLabel.contains("All profiles"), "default label names all-profiles scope")
            expect(inheritedLabel.contains("inherited Hermes home"), "inherited label discloses the inherited root")
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"scope\":\"device\",\"coverage\":\"bounded local history\"}}"
            ))
            let receiptInherited = formatUsageReceipt(rec, loadState: .success, launchScope: .inheritedHermesHome)
            expect(receiptInherited.contains("Collected under: This Mac · inherited Hermes home (may not cover all profiles)"),
                   "receipt carries the measured (inherited) scope")
            expect(receiptInherited.contains("Scope: device (intended, not proven complete)"),
                   "receipt still separates the producer intent label from the measured scope")
            let receiptDefault = formatUsageReceipt(rec, loadState: .success, launchScope: .appDefaultRoot)
            expect(receiptDefault.contains("Collected under: This Mac · All profiles"),
                   "receipt carries the measured (default) scope")
        }

        print("A1 residual: emptySection scope caveat and store paths derive from the measured launch scope")
        do {
            // Production helpers the emptySection view body calls — the same
            // pattern as modelRowTotalText/Help (slice-1 A7): no local mirror
            // of the routing, so deleting or re-hardcoding the view helper
            // fails these assertions.
            let caveatDefault = emptySectionScopeCaveat(launchScope: .appDefaultRoot)
            expect(caveatDefault.contains(scopeDescription(launchScope: .appDefaultRoot)),
                   "default caveat embeds the shared scope description, got '\(caveatDefault)'")
            let caveatInherited = emptySectionScopeCaveat(launchScope: .inheritedHermesHome)
            expect(caveatInherited.contains(scopeDescription(launchScope: .inheritedHermesHome)),
                   "inherited caveat embeds the shared scope description, got '\(caveatInherited)'")
            // The pre-fix defect asserted the DEFAULT scope ("this device,
            // all profiles") unconditionally. The inherited label's own
            // "(may not cover all profiles)" is a disclaimer, not an
            // assertion — so assert on the defect's actual wording.
            expect(!caveatInherited.contains("this device"),
                   "inherited caveat must not carry the hardcoded 'this device' wording, got '\(caveatInherited)'")
            expect(!caveatInherited.contains(scopeDescription(launchScope: .appDefaultRoot)),
                   "inherited caveat must not embed the DEFAULT scope description, got '\(caveatInherited)'")
            expect(caveatDefault != caveatInherited,
                   "caveat differs between default and inherited scopes")
            expect(caveatDefault.contains("read-only") && caveatDefault.contains("never creates"),
                   "caveat truthfully describes read-only non-creating behavior, got '\(caveatDefault)'")
            expect(!caveatDefault.contains("create an empty file"),
                   "caveat no longer carries stale empty-file fallback claim")

            let pathsDefault = emptySectionStorePaths(launchScope: .appDefaultRoot)
            expect(pathsDefault == ["~/.hermes/state.db", "~/.hermes/profiles/*/state.db"],
                   "default store paths name the app root stores, got \(pathsDefault)")
            let pathsInherited = emptySectionStorePaths(launchScope: .inheritedHermesHome)
            expect(pathsInherited != pathsDefault,
                   "inherited store paths differ from default")
            expect(!pathsInherited.contains(where: { $0.hasPrefix("~/.hermes") }),
                   "inherited store paths must not name ~/.hermes as the source, got \(pathsInherited)")
        }

        // ---- Palette contrast invariant (#21: reads production AppPalette values) ----
        print("Palette/#21: WCAG contrast invariant — production AppPalette tokens vs backgrounds")
        do {
            func srgbToLinear(_ c: Double) -> Double {
                let s = c / 255.0
                return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            func luminance(_ rgb: AppPalette.RGB) -> Double {
                0.2126 * srgbToLinear(rgb.r) + 0.7152 * srgbToLinear(rgb.g) + 0.0722 * srgbToLinear(rgb.b)
            }
            func ratio(_ fg: AppPalette.RGB, _ bg: AppPalette.RGB) -> Double {
                let L1 = luminance(fg)
                let L2 = luminance(bg)
                return (max(L1, L2) + 0.05) / (min(L1, L2) + 0.05)
            }

            let textTokens: [(String, AppPalette.RGB, AppPalette.RGB)] = [
                ("light primary", AppPalette.lightPrimary, AppPalette.lightBg),
                ("light secondary", AppPalette.lightSecondary, AppPalette.lightBg),
                ("light tertiary", AppPalette.lightTertiary, AppPalette.lightBg),
                ("dark primary", AppPalette.darkPrimary, AppPalette.darkBg),
                ("dark secondary", AppPalette.darkSecondary, AppPalette.darkBg),
                ("dark tertiary", AppPalette.darkTertiary, AppPalette.darkBg),
                ("light primary on card", AppPalette.lightPrimary, AppPalette.lightCardBg),
                ("light secondary on card", AppPalette.lightSecondary, AppPalette.lightCardBg),
                ("light tertiary on card", AppPalette.lightTertiary, AppPalette.lightCardBg),
                ("dark primary on card", AppPalette.darkPrimary, AppPalette.darkCardBg),
                ("dark secondary on card", AppPalette.darkSecondary, AppPalette.darkCardBg),
                ("dark tertiary on card", AppPalette.darkTertiary, AppPalette.darkCardBg),
            ]
            for (name, fg, bg) in textTokens {
                let r = ratio(fg, bg)
                expect(r >= 4.5, "\(name) = \(String(format: "%.3f", r)):1 >= 4.5:1")
            }

            let graphicTokens: [(String, AppPalette.RGB, AppPalette.RGB)] = [
                ("light accent orange", AppPalette.lightAccentOrange, AppPalette.lightBg),
                ("light accent green", AppPalette.lightAccentGreen, AppPalette.lightBg),
                ("dark accent orange", AppPalette.darkAccentOrange, AppPalette.darkBg),
                ("dark accent green", AppPalette.darkAccentGreen, AppPalette.darkBg),
                ("light scopedWarning", AppPalette.lightScopedWarning, AppPalette.lightBg),
                ("dark scopedWarning", AppPalette.darkScopedWarning, AppPalette.darkBg),
                ("light scopedCopySuccess", AppPalette.lightScopedCopySuccess, AppPalette.lightBg),
                ("dark scopedCopySuccess", AppPalette.darkScopedCopySuccess, AppPalette.darkBg),
                ("light accent orange on card", AppPalette.lightAccentOrange, AppPalette.lightCardBg),
                ("light accent green on card", AppPalette.lightAccentGreen, AppPalette.lightCardBg),
                ("dark accent orange on card", AppPalette.darkAccentOrange, AppPalette.darkCardBg),
                ("dark accent green on card", AppPalette.darkAccentGreen, AppPalette.darkCardBg),
                ("light scopedWarning on card", AppPalette.lightScopedWarning, AppPalette.lightCardBg),
                ("dark scopedWarning on card", AppPalette.darkScopedWarning, AppPalette.darkCardBg),
                ("light scopedCopySuccess on card", AppPalette.lightScopedCopySuccess, AppPalette.lightCardBg),
                ("dark scopedCopySuccess on card", AppPalette.darkScopedCopySuccess, AppPalette.darkCardBg),
            ]
            for (name, fg, bg) in graphicTokens {
                let r = ratio(fg, bg)
                expect(r >= 3.0, "\(name) = \(String(format: "%.3f", r)):1 >= 3:1 (graphic)")
            }
        }

        // ---- Audit round-1 regression suite (#1, #7, #8, #9, #10, #12, #13, #16, #36) ----
        print("#1: qualified estimates round toward negative infinity (true lower bound)")
        do {
            expect(compactCost(0.016) == "$0.02", "unqualified compactCost(0.016) unchanged → $0.02")
            expect(compactCostFloor(0.016) == "$0.01", "qualified floor(0.016) → $0.01")
            expect(compactCostFloor(0.0199) == "$0.01", "qualified floor(0.0199) → $0.01")
            expect(compactCostFloor(0.00999) == "$0.0099", "qualified floor(0.00999) → $0.0099")
            expect(compactCostFloor(0.57) == "$0.57", "exact 0.57 stays $0.57 (no binary-float drop)")
            expect(compactCostFloor(19.99) == "$19.99", "exact 19.99 stays $19.99 (no binary-float drop)")
            expect(compactCostFloor(0.0) == "$0.00", "floor(0.0) → $0.00")
            expect(compactCostFloor(nil) == "—", "floor(nil) → —")

            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"estimatedUsd\":0.016,\"latestStatusRows\":{\"estimated\":1,\"unknown\":1}}," +
                "\"providers\":{\"p1\":{\"estimatedUsd\":0.016},\"p2\":{\"estimatedUsd\":null}}}," +
                "\"providerUsage\":{\"p1\":{\"tokens\":100,\"estimatedCostUsd\":0.016},\"p2\":{\"tokens\":50,\"estimatedCostUsd\":null}}}"
            ))
            expect(totalsCostChipText(rec) == "≥ $0.01", "#1: chip formats $0.016 unknown-contributor floor as '≥ $0.01', got '\(totalsCostChipText(rec))'")
            let receipt = formatUsageReceipt(rec, loadState: .success, launchScope: .appDefaultRoot)
            expect(receipt.contains("Estimated cost: ≥ $0.01 (sum of known providers;"),
                   "#1: receipt shares floored lower bound with chip")
        }

        print("#7: model uses accountingDate / producer updatedAt rather than refresh completion time")
        do {
            let cal = Calendar.current
            let yesterday = cal.date(byAdding: .day, value: -1, to: Date())!
            let yestStr = dayParser.string(from: yesterday)
            let m = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                    "\"updatedAt\":\"2026-12-06T23:55:00Z\",\"accountingDate\":\"\(yestStr)\",\"todayTotalTokens\":100}"
                )), elapsed: 0.05)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m)
            expect(m.isDayStale, "#7: yesterday's accountingDate marks model isDayStale=true even when just refreshed")
            expect(m.menuBarWarning, "#7: yesterday's accountingDate enables menuBarWarning")
            expect(dayAgeLabel(updatedAt: m.accountingDate) == "yesterday",
                   "#7: dayAgeLabel reports 'yesterday', got '\(dayAgeLabel(updatedAt: m.accountingDate))'")

            // #7 + R2 #16: Legacy record without accountingDate falls back to parsed
            // updatedAt (not receipt time). Derive yesterday from the SAME fixed local
            // reference clock so the assertion holds in every time zone (e.g. UTC+13).
            var comps = DateComponents(); comps.year = 2026; comps.month = 12; comps.day = 7; comps.hour = 12
            let fixedLocalNow = cal.date(from: comps)!
            let fixedLocalYesterday = cal.date(byAdding: .day, value: -1, to: fixedLocalNow)!
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime]
            let yesterdayISO = isoFormatter.string(from: fixedLocalYesterday)
            let legacyRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(yesterdayISO)\",\"todayTotalTokens\":50}"
            ))
            let legacyReceipt = formatUsageReceipt(legacyRec, loadState: .success, launchScope: .appDefaultRoot, now: fixedLocalNow)
            expect(legacyReceipt.contains("Daily estimate (yesterday): 50 tokens"),
                   "#7/R2#16: legacy receipt uses producer updatedAt day in any TZ, got '\(legacyReceipt)'")
        }

        print("#8 & #12: unreadable local usage and overflowing local counts still preserve valid quota observations")
        do {
            let future = Int(Date().timeIntervalSince1970) + 600
            let fetched = Int(Date().timeIntervalSince1970)
            let nousAccount = "{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\"," +
                "\"accountSelection\":\"Hermes-resolved credential; may differ from this conversation; not a pool total\"," +
                "\"fetchedAt\":\(fetched),\"expiresAt\":\(future),\"source\":\"hermes-account-usage\"," +
                "\"plan\":\"Pro\",\"windows\":[],\"available\":true,\"status\":\"observed\"," +
                "\"accessStatus\":\"allowed\",\"remainingUsd\":5.0,\"currency\":\"USD\"}"

            // Unreadable local store with valid Nous $5 quota
            let m1 = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                    "\"details\":{\"truncated\":true},\"accounts\":[\(nousAccount)]}"
                )), elapsed: 0.05)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m1)
            if case .unreadable = m1.loadState { expect(true, "#8: local state stays .unreadable") }
            else { expect(false, "#8: expected .unreadable, got \(m1.loadState)") }
            expect(m1.record == nil, "#8/F2: unreadable envelope still does not store local usage record")
            expect(m1.effectiveAccounts.count == 1 && m1.effectiveAccounts.first?.remainingUsd == 5.0,
                   "#8: valid Nous $5 quota preserved alongside .unreadable local usage")

            // Overflowing Int64 in local todayTotalTokens still preserves valid accounts
            let m2 = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                    "\"todayTotalTokens\":9223372036854775808,\"accounts\":[\(nousAccount)]}"
                )), elapsed: 0.05)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(m2)
            expect(m2.effectiveAccounts.count == 1 && m2.effectiveAccounts.first?.remainingUsd == 5.0,
                   "#12: valid quota observations preserved even when a local integer overflows Int64")

            // RecentDay with saturated null messageCount decodes cleanly
            let satRec = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"recentDays\":[{\"date\":\"2026-12-07\",\"messageCount\":null}],\"details\":{\"truncated\":true,\"saturated\":true}}"
            ))
            expect(satRec != nil && satRec?.recentDays?.first?.messageCount == nil && satRec?.details?.saturated == true,
                   "#12: saturated null RecentDay.messageCount and details.saturated decode cleanly")
        }

        print("#9: nextQuotaBoundary picks earliest future resetAt or expiresAt")
        do {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let snap = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: 1_699_999_900, expiresAt: 1_700_000_500, source: "test", plan: "Pro",
                windows: [
                    AccountWindow(label: "Past", usedPercent: 100, remainingPercent: 0, resetAt: 1_699_999_990),
                    AccountWindow(label: "Soon", usedPercent: 50, remainingPercent: 50, resetAt: 1_700_000_120),
                    AccountWindow(label: "Nil", usedPercent: 10, remainingPercent: 90, resetAt: nil),
                ],
                available: true, status: "observed", accessStatus: "allowed",
                remainingUsd: 12.25, currency: "USD"
            )
            let b1 = nextQuotaBoundary(accounts: [snap], now: now)
            expect(b1 == Date(timeIntervalSince1970: 1_700_000_120), "#9: earliest boundary is Soon.resetAt")
            // Once Soon.resetAt passes, next boundary is snap.expiresAt
            let b2 = nextQuotaBoundary(accounts: [snap], now: Date(timeIntervalSince1970: 1_700_000_121))
            expect(b2 == Date(timeIntervalSince1970: 1_700_000_500), "#9: after resetAt passes, next boundary is expiresAt")
            // Once expired, no boundary remains
            let b3 = nextQuotaBoundary(accounts: [snap], now: Date(timeIntervalSince1970: 1_700_000_501))
            expect(b3 == nil, "#9: after expiresAt passes, no future boundary remains")
        }

        print("#10: canonical providerKeySpace uses exact lookup; legacy cleanProvider trims after truncation")
        do {
            expect(cleanProvider(String(repeating: "a", count: 31) + " suffix") == String(repeating: "a", count: 31),
                   "#10: cleanProvider trims trailing space left after 32-char truncation")
            let canonical = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"providerUsage\":{\"nous\":{\"tokens\":100}}," +
                "\"details\":{\"providerKeySpace\":\"canonical\",\"providers\":{\" nous \":{\"estimatedUsd\":1.0},\"nous\":{\"estimatedUsd\":0.5}}}}"
            ))
            expect(resolveProviderCost(rec: canonical, providerName: "nous", legacyCost: nil) == 0.5,
                   "#10: canonical providerKeySpace performs exact lookup (0.5, does not fold ' nous ')")
        }

        print("#13: receipt describes retained snapshot coverage separately from refresh progress/failure")
        do {
            let partialRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"2026-12-06T12:00:00Z\",\"accountingDate\":\"2026-12-06\",\"todayTotalTokens\":100," +
                "\"details\":{\"truncated\":true,\"totals\":{\"tokens\":500,\"calls\":5,\"estimatedUsd\":0.25}}}"
            ))
            let loadingReceipt = formatUsageReceipt(partialRec, loadState: .loading, launchScope: .appDefaultRoot)
            expect(!loadingReceipt.contains("Status: not yet collected"),
                   "#13: copying retained record during .loading never says 'not yet collected'")
            expect(loadingReceipt.contains("Status: partial collection"),
                   "#13: copying retained record during .loading preserves partial coverage status")
            expect(loadingReceipt.contains("Refresh: in progress (showing previous data)"),
                   "#13: copying during .loading reports refresh progress in separate field")

            let stalePartialReceipt = formatUsageReceipt(partialRec, loadState: .stale("timeout"), launchScope: .appDefaultRoot)
            expect(stalePartialReceipt.contains("Status: partial collection"),
                   "#13: stale receipt does NOT mask retained partial collection status")
            expect(stalePartialReceipt.contains("Refresh: failed (showing previous data)"),
                   "#13: stale receipt reports refresh failure in separate field")
        }

        print("#16 & #36: accountAccessibilityLabel includes plan, Allowed, AND both windows + USD credit independently")
        do {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let combinedSnap = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: 1_699_999_900, expiresAt: 1_700_000_500, source: "hermes-account-usage",
                plan: "Pro",
                windows: [
                    AccountWindow(label: "Weekly", usedPercent: 25, remainingPercent: 75, resetAt: 1_700_000_120)
                ],
                available: true, status: "observed", accessStatus: "allowed",
                remainingUsd: 12.25, currency: "USD"
            )
            let beforeReset = accountAccessibilityLabel(combinedSnap, now: now)
            expect(beforeReset.contains("Nous"), "#16: includes provider")
            expect(beforeReset.contains("Allowed"), "#16: includes Allowed access status, got '\(beforeReset)'")
            expect(beforeReset.contains("Pro"), "#16: includes plan name, got '\(beforeReset)'")
            expect(beforeReset.contains("Weekly 75% remaining"), "#36: includes quota window")
            expect(beforeReset.contains("$12.25 remaining credit"), "#36: includes independent USD credit alongside window, got '\(beforeReset)'")

            // After window resetAt passes (before snapshot expiresAt): stale % omitted, USD credit remains!
            let afterReset = accountAccessibilityLabel(combinedSnap, now: Date(timeIntervalSince1970: 1_700_000_200))
            expect(!afterReset.contains("75%"), "#16/#36: post-reset omits stale percentage")
            expect(afterReset.contains("Weekly reset passed, awaiting re-observation"), "#36: post-reset announces reset passed")
            expect(afterReset.contains("$12.25 remaining credit"), "#36: post-reset retains valid USD credit until snapshot expiry")

            // After snapshot expiresAt passes: NO stale percentage or credit announced!
            let afterExpiry = accountAccessibilityLabel(combinedSnap, now: Date(timeIntervalSince1970: 1_700_000_600))
            expect(!afterExpiry.contains("75%") && !afterExpiry.contains("$12.25"),
                   "#16: expired snapshot omits all stale allowances, got '\(afterExpiry)'")
            expect(afterExpiry.contains("Freshness: expired"), "#16: expired snapshot announces expired freshness")
        }

        // ---- Round 2 regression tests (R2 #2, #8, #9) ----
        print("R2 #2: overflowing ModelUsage and fallback sums never trap")
        do {
            let twoTo62 = 1 << 62
            let overflowModel = ModelUsage(
                inputTokens: twoTo62,
                outputTokens: twoTo62,
                cacheReadInputTokens: 0,
                cacheCreationInputTokens: 0
            )
            expect(overflowModel.hasAnyComponent, "R2 #2: overflow model has observed components")
            expect(overflowModel.checkedTotalTokens == nil, "R2 #2: checkedTotalTokens is nil on Int overflow")
            expect(overflowModel.didTotalOverflow, "R2 #2: didTotalOverflow is true")
            expect(modelRowTotalText(recordedTotal: overflowModel.checkedTotalTokens, mu: overflowModel) == "—",
                   "R2 #2: overflowing model row total renders '—'")
            expect(modelRowTotalHelp(recordedTotal: overflowModel.checkedTotalTokens, mu: overflowModel).contains("unavailable"),
                   "R2 #2: overflowing model row help explains unavailability")
            let overflowAx = formatModelAccessibilityLabel(modelName: "big-model", mu: overflowModel)
            expect(overflowAx.contains("total tokens unavailable"), "R2 #2: overflowing model AX does not trap and states unavailable, got '\(overflowAx)'")

            let overflowRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{\"big\":{\"inputTokens\":\(twoTo62),\"outputTokens\":\(twoTo62),\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0}," +
                "\"small\":{\"inputTokens\":10,\"outputTokens\":5,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0}}}"
            ))
            let sorted = sortedModelEntries(overflowRec)
            expect(sorted.count == 2 && sorted.first?.0 == "big" && sorted.first?.1 == nil,
                   "R2 #2: sortedModelEntries handles overflowing model without trapping")
            let fallbackDisp = totalsTokensDisplay(overflowRec)
            expect(fallbackDisp.value == "—" && fallbackDisp.help.contains("unavailable"),
                   "R2 #2: fallback totalsTokensDisplay handles overflow without trapping")
        }

        print("R2 #8: per-component partial coverage marks affected components and totals as partial")
        do {
            let mixedPartial = try! JSONDecoder().decode(ModelUsage.self, from: jsonData(
                "{\"inputTokens\":18,\"outputTokens\":4,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0," +
                "\"partialComponents\":[\"outputTokens\"]}"
            ))
            expect(mixedPartial.hasAllComponents && mixedPartial.hasPartialComponent && mixedPartial.isPartiallyObserved,
                   "R2 #8: non-null model with partialComponents is recognized as partially observed")
            expect(modelComponentDisplay(mixedPartial.inputTokens, partial: mixedPartial.isComponentPartial("inputTokens")) == "18",
                   "R2 #8: complete component renders exact '18'")
            expect(modelComponentDisplay(mixedPartial.outputTokens, partial: mixedPartial.isComponentPartial("outputTokens")) == "≥ 4",
                   "R2 #8: partial component renders '≥ 4'")
            expect(modelRowTotalText(recordedTotal: mixedPartial.checkedTotalTokens, mu: mixedPartial) == "≥ 22",
                   "R2 #8: model total with partial component renders '≥ 22'")
            let ax = formatModelAccessibilityLabel(modelName: "m", mu: mixedPartial)
            expect(ax.contains("at least 22 total (partial components)") && ax.contains("Output at least 4 (partial)"),
                   "R2 #8: AX announces partial total and partial output component, got '\(ax)'")
        }

        print("R2 #9: qualified partial token counts round DOWN (true lower bound)")
        do {
            expect(compactTokens(1_599) == "1.6k", "unqualified compactTokens(1599) unchanged → 1.6k")
            expect(compactTokensFloor(1_599) == "1.5k", "R2 #9: compactTokensFloor(1599) → 1.5k (true lower bound)")
            expect(compactTokensFloor(9_999) == "9.9k", "R2 #9: compactTokensFloor(9999) → 9.9k")
            expect(compactTokensFloor(10_999) == "10k", "R2 #9: compactTokensFloor(10999) → 10k")
            expect(compactTokensFloor(999_999) == "999k", "R2 #9: compactTokensFloor(999999) → 999k")
            expect(compactTokensFloor(1_599_999) == "1.5M", "R2 #9: compactTokensFloor(1599999) → 1.5M")
            let partial1599 = ModelUsage(inputTokens: 1_599, outputTokens: nil, cacheReadInputTokens: nil, cacheCreationInputTokens: nil)
            expect(modelRowTotalText(recordedTotal: 1_599, mu: partial1599) == "≥ 1.5k",
                   "R2 #9: model row formats 1,599 partial as '≥ 1.5k', got '\(modelRowTotalText(recordedTotal: 1_599, mu: partial1599))'")
            let partialRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{\"m\":{\"inputTokens\":1599}}}"
            ))
            expect(totalsTokensDisplay(partialRec).value == "≥ 1.5k",
                   "R2 #9: fallback totals chip formats 1,599 partial as '≥ 1.5k', got '\(totalsTokensDisplay(partialRec).value)'")
        }

        print("R3 #3: Swift qualifies recorded history, today, and provider totals when partialTokens/tokensPartial is set")
        do {
            let mixedRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":1599,\"todayTokensPartial\":true," +
                "\"providerUsage\":{\"nous\":{\"tokens\":1599,\"tokensPartial\":true,\"estimatedCostUsd\":0.04}}," +
                "\"details\":{\"truncated\":true,\"totals\":{\"tokens\":1599,\"partialTokens\":true,\"estimatedUsd\":0.04}}}"
            ))
            let totDisp = totalsTokensDisplay(mixedRec)
            expect(totDisp.value == "≥ 1.5k" && totDisp.isPartial,
                   "R3 #3: recorded details.totals with partialTokens=true qualifies with floor '≥ 1.5k', got '\(totDisp.value)'")
            let dayDisp = todayTokensCellDisplay(mixedRec)
            expect(dayDisp.value == "≥ 1.5k" && dayDisp.help.contains("At least 1,599"),
                   "R3 #3: todayTokensCellDisplay with todayTokensPartial=true qualifies '≥ 1.5k', got '\(dayDisp.value)'")
            let provDisp = providerTokensDisplay(mixedRec.providerUsage!["nous"]!)
            expect(provDisp.value == "≥ 1.5k" && provDisp.help.contains("At least 1,599"),
                   "R3 #3: providerTokensDisplay with tokensPartial=true qualifies '≥ 1.5k', got '\(provDisp.value)'")
            let receipt = formatUsageReceipt(mixedRec, loadState: .success, launchScope: .appDefaultRoot)
            expect(receipt.contains("Daily estimate") && receipt.contains("at least 1,599 tokens"),
                   "R3 #3: receipt qualifies partial daily estimate")
            expect(receipt.contains("Recorded history: at least 1,599 tokens"),
                   "R3 #3: receipt qualifies partial recorded history")
        }

        // ---- Tier 1 Swift audit fixes (#5.1, #5.5, #5.6, #5.10, #5.11, #5.12, #5.13, #5.15) ----
        print("Tier 1 (#5.1): formatUsageReceipt unknownCallRows == 0 / 1 / N")
        do {
            let fixtureRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/TotalsChip")
            let currentFixture = try! JSONDecoder().decode(
                UsageRecord.self,
                from: Data(contentsOf: fixtureRoot.appendingPathComponent("t9-current-collector.json"))
            )
            expect(currentFixture.details?.totals?.unknownCallRows == 0,
                   "t9-current-collector fixture carries unknownCallRows == 0")
            let zeroReceipt = formatUsageReceipt(currentFixture, loadState: .success, launchScope: .appDefaultRoot)
            let zeroCallsLine = zeroReceipt.components(separatedBy: "\n").first { $0.hasPrefix("Reported calls: ") } ?? ""
            expect(zeroCallsLine == "Reported calls: 2",
                   "unknownCallRows == 0 omits unavailable suffix, got '\(zeroCallsLine)'")
            expect(!zeroReceipt.contains("call count unavailable for 0"),
                   "receipt never prints 'call count unavailable for 0 rows'")

            let oneUnknown = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"tokens\":100,\"calls\":2,\"unknownCallRows\":1}}}"
            ))
            let oneReceipt = formatUsageReceipt(oneUnknown, loadState: .success, launchScope: .appDefaultRoot)
            let oneCallsLine = oneReceipt.components(separatedBy: "\n").first { $0.hasPrefix("Reported calls: ") } ?? ""
            expect(oneCallsLine == "Reported calls: 2 (call count unavailable for 1 row)",
                   "unknownCallRows == 1 uses singular '1 row', got '\(oneCallsLine)'")

            let threeUnknown = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"tokens\":100,\"calls\":2,\"unknownCallRows\":3}}}"
            ))
            let threeReceipt = formatUsageReceipt(threeUnknown, loadState: .success, launchScope: .appDefaultRoot)
            let threeCallsLine = threeReceipt.components(separatedBy: "\n").first { $0.hasPrefix("Reported calls: ") } ?? ""
            expect(threeCallsLine == "Reported calls: 2 (call count unavailable for 3 rows)",
                   "unknownCallRows == 3 uses plural '3 rows', got '\(threeCallsLine)'")

            let nilCallsWithUnknown = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"tokens\":100,\"calls\":null,\"unknownCallRows\":2}}}"
            ))
            let nilCallsReceipt = formatUsageReceipt(nilCallsWithUnknown, loadState: .success, launchScope: .appDefaultRoot)
            let nilCallsLine = nilCallsReceipt.components(separatedBy: "\n").first { $0.hasPrefix("Reported calls: ") } ?? ""
            expect(nilCallsLine == "Reported calls: unavailable (call count unavailable for 2 rows)",
                   "nil calls with unknownCallRows > 0 still notes missing rows, got '\(nilCallsLine)'")
        }

        print("Tier 1 (#5.12): preserve existing data and accounts during .loading refreshes")
        do {
            let populatedRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":100}"
            ))
            let noDataRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false}"
            ))
            let future = Date().timeIntervalSince1970 + 600
            let sampleSnap = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: future - 600, expiresAt: future, source: "test", plan: "Pro",
                windows: [], available: true, status: "observed", accessStatus: "allowed",
                remainingUsd: 5.0, currency: "USD"
            )

            // Routing predicates
            expect(shouldShowLoadingPlaceholder(loadState: .initial, record: nil, accounts: []),
                   "initial empty state shows loading placeholder")
            expect(shouldShowLoadingPlaceholder(loadState: .loading, record: nil, accounts: []),
                   "first loading with no retained data shows loading placeholder")
            expect(!shouldShowLoadingPlaceholder(loadState: .loading, record: populatedRec, accounts: []),
                   "refresh with retained record does NOT blank to loading placeholder")
            expect(!shouldShowLoadingPlaceholder(loadState: .loading, record: nil, accounts: [sampleSnap]),
                   "refresh with retained accounts does NOT blank to loading placeholder")
            expect(!shouldShowAccountsSection(loadState: .loading, record: nil, accounts: []),
                   "initial loading hides accounts section")
            expect(shouldShowAccountsSection(loadState: .loading, record: populatedRec, accounts: []),
                   "loading with retained populated record keeps accounts section routed")
            expect(shouldShowAccountsSection(loadState: .loading, record: nil, accounts: [sampleSnap]),
                   "loading with retained accounts keeps accounts section visible")
            expect(!shouldShowAccountsSection(loadState: .loading, record: noDataRec, accounts: []),
                   "loading with noData record and no accounts hides accounts section")
            expect(shouldShowAccountsSection(loadState: .loading, record: noDataRec, accounts: [sampleSnap]),
                   "loading with noData record and accounts keeps accounts section visible")

            // Live UsageModel mid-refresh check using GatedExecutor
            let gated = GatedExecutor([
                CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":111}"
                )), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":222}"
                )), elapsed: 0.01),
            ], blockOnCall: 2)
            let m = await MainActor.run { UsageModel(executor: gated, collectorTimeout: 5) }
            _ = await drainModel(m)
            expect(m.loadState == .success && m.record?.todayTotalTokens == 111, "first load populates record")

            await MainActor.run { m.refresh() }
            let entered = await gated.waitForBlockedCall(timeoutSeconds: 2)
            expect(entered, "second refresh entered background executor")
            let midState = await MainActor.run { (m.isLoading, m.loadState, m.record?.todayTotalTokens,
                                                  shouldShowLoadingPlaceholder(loadState: m.loadState, record: m.record, accounts: m.effectiveAccounts),
                                                  shouldShowAccountsSection(loadState: m.loadState, record: m.record, accounts: m.effectiveAccounts)) }
            expect(midState.0 == true && midState.1 == .loading, "model is actively loading during second refresh")
            expect(midState.2 == 111, "prior record remains intact mid-refresh")
            expect(midState.3 == false, "loading placeholder suppressed while prior record is retained")
            expect(midState.4 == true, "accounts section stays routed while prior record is retained")

            gated.releaseBlockedCall.signal()
            _ = await drainModel(m)
            expect(m.loadState == .success && m.record?.todayTotalTokens == 222, "second refresh lands updated record")
        }

        print("Tier 1 (#5.10): menuBarPresentation — single warning icon, no permanent ellipsis, exact AX, truncated in help")
        do {
            let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
            let normalRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":145500}"
            ))
            let normal = menuBarPresentation(
                record: normalRec, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(normal.symbolName == "chart.bar.fill", "normal uses chart icon")
            expect(normal.statusText == "146k", "normal compact statusText is 146k, got '\(normal.statusText)'")
            expect(!normal.statusText.contains("⚠︎"), "normal statusText has no warning glyph")
            expect(normal.help.contains("145,500 tokens"), "normal help carries exact count")
            expect(normal.accessibilityLabel.contains("145,500 tokens") && !normal.accessibilityLabel.contains("146k"),
                   "A8: normal AX announces exact 145,500 tokens, not compact 146k, got '\(normal.accessibilityLabel)'")

            // Stale warning with tokens: warning icon ONLY in symbolName, NO duplicate ⚠︎ in statusText
            let stale = menuBarPresentation(
                record: normalRec, loadState: .stale("timeout"), isStale: true, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(stale.symbolName == "exclamationmark.triangle.fill", "stale uses warning SF Symbol")
            expect(stale.statusText == "146k" && !stale.statusText.contains("⚠︎"),
                   "stale statusText drops duplicate ⚠︎ glyph, got '\(stale.statusText)'")
            expect(stale.help.contains("Warning:") && stale.help.contains("refresh failed"),
                   "stale help explains warning reason, got '\(stale.help)'")
            expect(stale.accessibilityLabel.contains("145,500 tokens") && stale.accessibilityLabel.contains("warning:") && !stale.accessibilityLabel.contains("⚠︎"),
                   "stale AX announces exact tokens + warning words with no raw glyph, got '\(stale.accessibilityLabel)'")

            // Partial + truncated record: floor statusText + partial collection in help & AX
            let partialTrunc = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":1599,\"todayTokensPartial\":true,\"details\":{\"truncated\":true}}"
            ))
            let ptPres = menuBarPresentation(
                record: partialTrunc, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(ptPres.statusText == "≥ 1.5k", "partial today floors to ≥ 1.5k, got '\(ptPres.statusText)'")
            expect(ptPres.help.contains("at least 1,599 tokens") && ptPres.help.contains("Partial local collection"),
                   "help surfaces partial tokens and details.truncated, got '\(ptPres.help)'")
            expect(ptPres.accessibilityLabel.contains("at least 1,599 tokens") && ptPres.accessibilityLabel.contains("partial local collection"),
                   "AX surfaces partial tokens and truncation, got '\(ptPres.accessibilityLabel)'")

            // Initial loading uses "…"; terminal no-token states use "—", never permanent "…"
            let loadingEmpty = menuBarPresentation(
                record: nil, loadState: .loading, isStale: false, isDayStale: false,
                accountingDate: nil, updatedAt: nil, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(loadingEmpty.statusText == "…" && loadingEmpty.accessibilityLabel == "Hermes usage: loading",
                   "initial loading renders ellipsis and 'loading' AX, got '\(loadingEmpty.statusText)' / '\(loadingEmpty.accessibilityLabel)'")

            let noDataPres = menuBarPresentation(
                record: nil, loadState: .noData, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(noDataPres.statusText == "—" && noDataPres.symbolName == "chart.bar.fill",
                   ".noData renders em dash without warning icon, got '\(noDataPres.statusText)'")
            expect(!noDataPres.accessibilityLabel.contains("…"), ".noData AX never announces ellipsis")

            let failedPres = menuBarPresentation(
                record: nil, loadState: .failed("boom"), isStale: false, isDayStale: false,
                accountingDate: nil, updatedAt: nil, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(failedPres.statusText == "—" && failedPres.symbolName == "exclamationmark.triangle.fill",
                   ".failed renders em dash with warning icon, got '\(failedPres.statusText)'")
            expect(failedPres.help.contains("Warning:") && failedPres.help.contains("update failed"),
                   ".failed help names warning reason, got '\(failedPres.help)'")

            let costOnlyRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true}"
            ))
            let costOnlyPres = menuBarPresentation(
                record: costOnlyRec, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(costOnlyPres.statusText == "—", "cost-only day renders em dash, not ellipsis")
            expect(costOnlyPres.help.contains("tokens unavailable (not zero)"), "cost-only help clarifies not zero")
        }

        print("Tier 1 (#5.5): workloadsSection partialTokens, unknownCallRows, tooltips, hasNilWorkloadCost")
        do {
            let workloadRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"tasks\":{" +
                "\"other\":{\"tokens\":9000,\"calls\":10,\"estimatedUsd\":0.10}," +
                "\"ordinary\":{\"tokens\":null,\"calls\":3,\"estimatedUsd\":null}," +
                "\"alpha\":{\"tokens\":1599,\"partialTokens\":true,\"calls\":1250,\"unknownCallRows\":1,\"estimatedUsd\":0.05}," +
                "\"beta\":{\"tokens\":0,\"calls\":0,\"estimatedUsd\":0.0}" +
                "}}}"
            ))
            let entries = sortedTaskEntries(workloadRec)
            expect(entries.map(\.name) == ["alpha", "beta", "ordinary", "other"],
                   "sortedTaskEntries orders explicit observed -> explicit zero -> ordinary -> other, got \(entries.map(\.name))")
            expect(entries[0].partialTokens == true && entries[0].unknownCallRows == 1,
                   "sortedTaskEntries preserves partialTokens and unknownCallRows")

            let alphaTok = workloadTokensDisplay(tokens: entries[0].tokens, partialTokens: entries[0].partialTokens)
            expect(alphaTok.value == "≥ 1.5k" && alphaTok.help.contains("At least 1,599 tokens"),
                   "partial workload tokens floor to '≥ 1.5k' with exact help, got '\(alphaTok.value)' / '\(alphaTok.help)'")
            let nilTok = workloadTokensDisplay(tokens: nil, partialTokens: false)
            expect(nilTok.value == "—" && nilTok.help.contains("not zero"),
                   "nil workload tokens render em dash with not-zero help")

            let alphaCalls = workloadCallsDisplay(calls: entries[0].calls, unknownCallRows: entries[0].unknownCallRows)
            expect(alphaCalls.value == "1.2k" && alphaCalls.help.contains("1,250 reported calls") && alphaCalls.help.contains("1 usage row"),
                   "workloadCallsDisplay provides exact count + unknown rows help, got '\(alphaCalls.help)'")

            let alphaAx = formatWorkloadAccessibilitySummary(entries[0])
            expect(alphaAx.contains("at least 1,599 tokens") && alphaAx.contains("call count unavailable for 1 usage row"),
                   "workload AX qualifies partial tokens and unknown call rows, got '\(alphaAx)'")

            expect(hasNilWorkloadCost(workloadRec), "hasNilWorkloadCost detects nil task estimatedUsd")
            let cleanTasksRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"tasks\":{\"alpha\":{\"tokens\":100,\"calls\":1,\"estimatedUsd\":0.01}}}}"
            ))
            expect(!hasNilWorkloadCost(cleanTasksRec), "hasNilWorkloadCost false when all tasks have costs")
        }

        print("Tier 1 (#5.6): todayTokensByModel partial qualification, pin 'other' last, shortName")
        do {
            let todayModelRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":5000,\"todayTokensPartial\":true," +
                "\"todayTokensByModel\":{\"other\":99999,\"anthropic/claude-sonnet-4\":1599,\"openai/gpt-5\":2000}}"
            ))
            let sortedToday = sortedTodayModelEntries(todayModelRec)
            expect(sortedToday.map(\.key) == ["openai/gpt-5", "anthropic/claude-sonnet-4", "other"],
                   "sortedTodayModelEntries pins 'other' last even when largest, got \(sortedToday.map(\.key))")
            expect(todayModelDisplayLabel("other") == "Other models", "'other' renders as 'Other models'")
            expect(todayModelDisplayLabel("anthropic/claude-sonnet-4") == "claude-sonnet-4", "shortName strips provider prefix")
            let partialDisp = todayModelTokensDisplay(tokens: 1599, isPartial: true)
            expect(partialDisp.value == "≥ 1.5k" && partialDisp.help.contains("At least 1,599 tokens"),
                   "todayTokensPartial floors today model entry to ≥ 1.5k, got '\(partialDisp.value)'")
            let exactDisp = todayModelTokensDisplay(tokens: 1599, isPartial: false)
            expect(exactDisp.value == "1.6k" && exactDisp.help == "1,599 tokens",
                   "non-partial today model entry uses compactTokens 1.6k")
        }

        print("Tier 1 (#5.11): provider row exact accessibility summary")
        do {
            let pPartial = ProviderUsage(tokens: 1599, subscriptionTokens: nil, estimatedCostUsd: nil, tokensPartial: true)
            let pAx = formatProviderAccessibilitySummary(providerName: "anthropic", usage: pPartial, costUsd: nil)
            expect(pAx == "Anthropic, at least 1,599 tokens (some token counts unavailable), Cost unavailable; not zero",
                   "provider AX exposes exact partial tokens and nil cost, got '\(pAx)'")
            let pClean = ProviderUsage(tokens: 145500, subscriptionTokens: nil, estimatedCostUsd: 1.46, tokensPartial: false)
            let pCleanAx = formatProviderAccessibilitySummary(providerName: "openai-codex", usage: pClean, costUsd: 1.46)
            expect(pCleanAx == "Codex, 145,500 tokens, Cost $1.46",
                   "provider AX uses display label + exact count + cost, got '\(pCleanAx)'")
        }

        print("Tier 1 (#5.13 & #5.15): TZ auto-update, negative-day guard, Double guards, stale-account refresh")
        do {
            expect(dayParser.timeZone == .autoupdatingCurrent, "dayParser uses autoupdatingCurrent TZ")
            expect(weekdayFormatter.timeZone == .autoupdatingCurrent, "weekdayFormatter uses autoupdatingCurrent TZ")

            // Future date (clock rollback / westward travel) never emits "-1 days old"
            let cal = Calendar.current
            var comps = DateComponents(); comps.year = 2026; comps.month = 9; comps.day = 14; comps.hour = 12
            let fixedNow = cal.date(from: comps)!
            let tomorrow = cal.date(byAdding: .day, value: 1, to: fixedNow)!
            let futureAge = dayAgeLabel(updatedAt: tomorrow, now: fixedNow)
            expect(futureAge == "2026-09-15" && !futureAge.hasPrefix("-") && !futureAge.contains("days old"),
                   "dayAgeLabel guards negative days → YYYY-MM-DD, got '\(futureAge)'")
            let futureFooter = dayStaleFooterLabel(snapshotDay: tomorrow, now: fixedNow)
            expect(futureFooter == "2026-09-15" && !futureFooter.hasPrefix("-") && !futureFooter.contains("days old"),
                   "dayStaleFooterLabel guards negative days → YYYY-MM-DD, got '\(futureFooter)'")

            // Non-finite and out-of-Int-range Doubles never trap
            expect(formatPercent(.nan) == "—", "formatPercent(NaN) → '—'")
            expect(formatPercent(.infinity) == "—", "formatPercent(+inf) → '—'")
            expect(formatPercent(-.infinity) == "—", "formatPercent(-inf) → '—'")
            expect(formatPercent(1e20) == "—", "formatPercent(1e20) → '—' without Int trap")
            expect(formatResetTime(.nan, now: fixedNow) == "Reset time unavailable", "formatResetTime(NaN) safe")
            expect(formatResetTime(.infinity, now: fixedNow) == "Reset time unavailable", "formatResetTime(+inf) safe")
            expect(formatResetTime(1e25, now: fixedNow) == "Reset time unavailable", "formatResetTime(1e25) safe without Int trap")

            // hasStaleOrResetAccount + refreshIfStale triggers on expired or reset-crossed accounts
            let baseEpoch = fixedNow.timeIntervalSince1970
            let freshSnap = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: baseEpoch - 60, expiresAt: baseEpoch + 540, source: "test", plan: "Pro",
                windows: [AccountWindow(label: "5h", usedPercent: 20, remainingPercent: 80, resetAt: baseEpoch + 300)],
                available: true, status: "observed", accessStatus: "allowed", remainingUsd: 5.0, currency: "USD"
            )
            expect(!hasStaleOrResetAccount(accounts: [freshSnap], now: fixedNow), "fresh non-reset account is not stale")
            expect(hasStaleOrResetAccount(accounts: [freshSnap], now: Date(timeIntervalSince1970: baseEpoch + 301)),
                   "crossed window resetAt marks account stale")
            expect(hasStaleOrResetAccount(accounts: [freshSnap], now: Date(timeIntervalSince1970: baseEpoch + 601)),
                   "expired snapshot marks account stale")

            // Live UsageModel.refreshIfStale gates expired-account refreshes on cooldown (#8.2):
            // immediate reopen after refreshing an already-expired account must NOT storm-spawn
            // Python, whereas reopening after the 60s cooldown DOES trigger a re-read.
            let baseNow = Date()
            let nowEpoch = Int(baseNow.timeIntervalSince1970)
            let isoNow = ISO8601DateFormatter().string(from: baseNow)
            let afterCooldownDate = baseNow.addingTimeInterval(accountStaleRefreshCooldown + 5)
            let isoAfterCooldown = ISO8601DateFormatter().string(from: afterCooldownDate)
            let todayStr = calendarDayString(from: baseNow)
            let expiredAcctJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(isoNow)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":50," +
                "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\",\"accountSelection\":\"auto\"," +
                "\"fetchedAt\":\(nowEpoch - 700),\"expiresAt\":\(nowEpoch - 10),\"source\":\"test\",\"plan\":\"Pro\"," +
                "\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\",\"remainingUsd\":5.0,\"currency\":\"USD\"}]}"
            let refreshedAcctJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(isoAfterCooldown)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":55," +
                "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\",\"accountSelection\":\"auto\"," +
                "\"fetchedAt\":\(nowEpoch),\"expiresAt\":\(nowEpoch + 600),\"source\":\"test\",\"plan\":\"Pro\"," +
                "\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\",\"remainingUsd\":4.5,\"currency\":\"USD\"}]}"
            let freshAgainJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(ISO8601DateFormatter().string(from: afterCooldownDate.addingTimeInterval(35)))\"," +
                "\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":60," +
                "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\",\"accountSelection\":\"auto\"," +
                "\"fetchedAt\":\(nowEpoch),\"expiresAt\":\(nowEpoch + 600),\"source\":\"test\",\"plan\":\"Pro\"," +
                "\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\",\"remainingUsd\":4.5,\"currency\":\"USD\"}]}"
            let ex = ScriptedExecutor([
                CollectorOutcome(kind: .success(jsonData(expiredAcctJSON)), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(refreshedAcctJSON)), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(freshAgainJSON)), elapsed: 0.01),
            ])
            let mAcct = await MainActor.run { UsageModel(executor: ex, collectorTimeout: 5) }
            _ = await drainModel(mAcct)
            expect(ex.runCount == 1 && mAcct.record?.todayTotalTokens == 50, "initial fresh local load with expired account")
            // Immediate reopen (5s) AND reopen at 35s (>30s popover threshold but <60s cooldown)
            // must NOT storm-spawn Python for a persistently expired account (#8.2)
            await MainActor.run { mAcct.refreshIfStale(now: baseNow.addingTimeInterval(5)) }
            _ = await drainModel(mAcct)
            expect(ex.runCount == 1, "#8.2: refreshIfStale suppresses expired-account storm at 5s")
            await MainActor.run { mAcct.refreshIfStale(now: baseNow.addingTimeInterval(35)) }
            _ = await drainModel(mAcct)
            expect(ex.runCount == 1, "#8.2: refreshIfStale preserves 60s expired-account cooldown at 35s")
            // Once cooldown elapses, refreshIfStale re-reads disk for fresher exports
            await MainActor.run { mAcct.refreshIfStale(now: afterCooldownDate) }
            _ = await drainModel(mAcct)
            expect(ex.runCount == 2 && mAcct.record?.todayTotalTokens == 55,
                   "refreshIfStale triggered local re-read after cooldown elapsed for expired account snapshot")
            // Now both local record (5s old) and account are fresh — refreshIfStale should NOT re-run
            await MainActor.run { mAcct.refreshIfStale(now: afterCooldownDate.addingTimeInterval(5)) }
            _ = await drainModel(mAcct)
            expect(ex.runCount == 2, "refreshIfStale skips re-read when both local record (<30s) and accounts are fresh")
            // After 30s popover freshness threshold elapses with fresh accounts, refreshIfStale DOES refresh
            await MainActor.run { mAcct.refreshIfStale(now: afterCooldownDate.addingTimeInterval(35)) }
            _ = await drainModel(mAcct)
            expect(ex.runCount == 3 && mAcct.record?.todayTotalTokens == 60,
                   "refreshIfStale triggers popover-open refresh once data exceeds 30s freshness threshold")
        }

        // ---- Tier 2 Swift UI & Contract Tests (#5.3, #5.4, #6.15, Blind Spot #3, #6.12/#5.8, Blind Spot #1, #5.2) ----

        print("Tier 2 (#5.3): saturation detection, UI/receipt/menubar surfacing, and nil-token help text")
        do {
            let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
            let satByFlag = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"2025-06-15T12:00:00Z\",\"accountingDate\":\"2025-06-15\"," +
                "\"todayTotalTokens\":null," +
                "\"recentDays\":[{\"date\":\"2025-06-15\",\"messageCount\":null}]," +
                "\"modelUsage\":{\"m\":{\"inputTokens\":null,\"outputTokens\":null,\"cacheReadInputTokens\":null,\"cacheCreationInputTokens\":null}}," +
                "\"providerUsage\":{\"nous\":{\"tokens\":null,\"estimatedCostUsd\":0.5}}," +
                "\"details\":{\"truncated\":true,\"saturated\":true,\"totals\":{\"tokens\":null,\"calls\":5,\"estimatedUsd\":0.5}," +
                "\"tasks\":{\"ordinary\":{\"tokens\":null,\"calls\":5,\"estimatedUsd\":0.5}}}}"
            ))
            expect(isRecordSaturated(satByFlag), "details.saturated == true detected")

            let satByWarning = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"truncated\":false,\"saturated\":false,\"warnings\":[\"counter_saturated\"]}}"
            ))
            expect(isRecordSaturated(satByWarning), "warnings containing 'counter_saturated' detected even if saturated flag false")

            let notSat = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"truncated\":false,\"saturated\":false,\"warnings\":[]}}"
            ))
            expect(!isRecordSaturated(notSat), "non-saturated record returns false")

            // Nil-token help text must explain 64-bit saturation, NOT "Tokens not observed; not zero"
            let satToday = todayTokensCellDisplay(satByFlag)
            expect(satToday.value == "—" && satToday.help.contains("64-bit") && !satToday.help.contains("not zero"),
                   "saturated nil todayTokens help explains 64-bit limit, got '\(satToday.help)'")

            let satTotals = totalsTokensDisplay(satByFlag)
            expect(satTotals.value == "—" && satTotals.help.contains("64-bit") && !satTotals.help.contains("not zero"),
                   "saturated nil totalsTokens help explains 64-bit limit, got '\(satTotals.help)'")

            let satProv = providerTokensDisplay(satByFlag.providerUsage!["nous"]!, saturated: true)
            expect(satProv.value == "—" && satProv.help.contains("64-bit") && !satProv.help.contains("not zero"),
                   "saturated nil providerTokens help explains 64-bit limit, got '\(satProv.help)'")

            let satProvAx = formatProviderAccessibilitySummary(
                providerName: "nous", usage: satByFlag.providerUsage!["nous"]!, costUsd: 0.5, saturated: true
            )
            expect(satProvAx.contains("64-bit") && !satProvAx.contains("not zero"),
                   "saturated provider AX explains 64-bit limit, got '\(satProvAx)'")

            let satTask = sortedTaskEntries(satByFlag).first!
            let satWorkTok = workloadTokensDisplay(tokens: satTask.tokens, partialTokens: satTask.partialTokens, saturated: true)
            expect(satWorkTok.value == "—" && satWorkTok.help.contains("64-bit") && !satWorkTok.help.contains("not zero"),
                   "saturated workload nil token help explains 64-bit limit, got '\(satWorkTok.help)'")
            let satWorkAx = formatWorkloadAccessibilitySummary(satTask, saturated: true)
            expect(satWorkAx.contains("64-bit") && !satWorkAx.contains("Tokens not recorded"),
                   "saturated workload AX explains 64-bit limit, got '\(satWorkAx)'")

            let satBarHelp = weekBarHelp(satByFlag.recentDays!.first!, saturated: true)
            expect(satBarHelp.contains("64-bit") && satBarHelp.contains("saturated"),
                   "saturated WeekBars help explains 64-bit limit, got '\(satBarHelp)'")
            let normalBarHelp = weekBarHelp(satByFlag.recentDays!.first!, saturated: false)
            expect(normalBarHelp == "2025-06-15 · Tokens unavailable",
                   "non-saturated WeekBars help unchanged, got '\(normalBarHelp)'")

            let satModelHelp = modelRowTotalHelp(recordedTotal: nil, mu: satByFlag.modelUsage!["m"], saturated: true)
            expect(satModelHelp.contains("64-bit") && !satModelHelp.contains("not observed"),
                   "saturated all-nil model help explains 64-bit limit, got '\(satModelHelp)'")
            let satModelAx = formatModelAccessibilityLabel(modelName: "m", mu: satByFlag.modelUsage!["m"]!, saturated: true)
            expect(satModelAx.contains("64-bit") && !satModelAx.contains("not observed"),
                   "saturated all-nil model AX explains 64-bit limit, got '\(satModelAx)'")

            // Receipt surfaces saturation notice and qualifies nil daily/history counts
            let satReceipt = formatUsageReceipt(satByFlag, loadState: .success, launchScope: .appDefaultRoot, now: fixedNow)
            expect(satReceipt.contains("Counter saturated") && satReceipt.contains("64-bit"),
                   "receipt surfaces saturation warning line, got '\(satReceipt)'")
            expect(satReceipt.contains("Daily estimate") && satReceipt.contains("counter saturated"),
                   "receipt qualifies nil daily estimate as counter saturated")
            expect(satReceipt.contains("Recorded history: unavailable (counter saturated"),
                   "receipt qualifies nil recorded history as counter saturated")

            // Menubar presentation warns on saturation (symbolName, help, AX)
            let satPres = menuBarPresentation(
                record: satByFlag, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(satPres.symbolName == "exclamationmark.triangle.fill",
                   "saturated record turns on menubar warning symbol")
            expect(satPres.help.contains("counter saturated") && satPres.help.contains("64-bit") && !satPres.help.contains("not zero"),
                   "saturated menubar help surfaces 64-bit saturation without misreporting 'not zero', got '\(satPres.help)'")
            expect(satPres.accessibilityLabel.contains("counter saturated") && satPres.accessibilityLabel.contains("64-bit") && !satPres.accessibilityLabel.contains("not zero"),
                   "saturated menubar AX surfaces 64-bit saturation, got '\(satPres.accessibilityLabel)'")

            // Live UsageModel.menuBarWarning flips true on saturated record
            let mSat = await MainActor.run { () -> UsageModel in
                let todayStr = dayParser.string(from: Date())
                let isoNow = ISO8601DateFormatter().string(from: Date())
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                    "\"updatedAt\":\"\(isoNow)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":null," +
                    "\"details\":{\"truncated\":true,\"saturated\":true,\"warnings\":[\"counter_saturated\"]}}"
                )), elapsed: 0.01)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(mSat)
            expect(mSat.loadState == .success && mSat.menuBarWarning,
                   "UsageModel.menuBarWarning is true when record is saturated")
        }

        print("Tier 2 (#5.4, #6.15, Blind Spot #3): typed details.warnings & details.stores classification and optional-only suppression")
        do {
            let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)

            // 1. Decode warnings & stores cleanly; verify backwards compat when omitted
            let withWarningsAndStores = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":1000," +
                "\"details\":{\"truncated\":true,\"warnings\":[\"store_unreadable\",\"sqlite_budget_exceeded\",\"usage_rows_capped\",\"missing_optional_tokens\"]," +
                "\"stores\":{\"found\":2,\"scanned\":1,\"failed\":1},\"totals\":{\"tokens\":5000,\"calls\":10}}}"
            ))
            expect(withWarningsAndStores.details?.stores == StoreCounts(found: 2, scanned: 1, failed: 1),
                   "details.stores decodes found/scanned/failed")
            expect(withWarningsAndStores.details?.warnings?.count == 4, "details.warnings decodes all 4 codes")

            let summary = classifyCollectionWarnings(withWarningsAndStores)
            expect(summary.isPartialCollection && !summary.isOptionalTokensOnly,
                   "failed store + omission warnings classified as partial collection")
            expect(summary.omissionWarnings == ["store_unreadable", "sqlite_budget_exceeded", "usage_rows_capped"],
                   "omissionWarnings strips missing_optional_tokens, got \(summary.omissionWarnings)")
            expect(summary.bannerText?.contains("some stores or activity may be omitted") == true,
                   "generalized banner copy used, got '\(summary.bannerText ?? "nil")'")
            expect(summary.bannerText?.contains("1 of 2 stores unreadable") == true,
                   "banner enriches with exact failed store count, got '\(summary.bannerText ?? "nil")'")
            expect(summary.bannerText?.contains("SQLite op budget exceeded") == true
                   && summary.bannerText?.contains("usage row/group cap reached (500k rows / 20k groups)") == true
                   && !(summary.bannerText?.contains("20k row cap reached") ?? false),
                   "banner enriches with budget and accurate 500k row / 20k group cap context, got '\(summary.bannerText ?? "nil")'")
            expect(!(summary.bannerText?.contains("older activity") ?? false),
                   "banner no longer claims 'totals may omit older activity'")
            expect(summary.contextReasons.filter { $0.contains("unreadable") }.count == 1,
                   "does not duplicate generic 'store unreadable' when exact store count is present, got \(summary.contextReasons)")

            let partialPres = menuBarPresentation(
                record: withWarningsAndStores, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(partialPres.help.contains("Partial local collection (1 of 2 stores unreadable"),
                   "menubar help enriches partial collection with store/warning context, got '\(partialPres.help)'")
            expect(partialPres.accessibilityLabel.contains("partial local collection (1 of 2 stores unreadable"),
                   "menubar AX enriches partial collection with context, got '\(partialPres.accessibilityLabel)'")

            let partialReceipt = formatUsageReceipt(withWarningsAndStores, loadState: .success, launchScope: .appDefaultRoot, now: fixedNow)
            expect(partialReceipt.contains("Status: partial collection (1 of 2 stores unreadable"),
                   "receipt surfaces enriched partial collection context, got '\(partialReceipt)'")

            // 2. Blind Spot #3: optional-component-only absence MUST NOT alarm with "Partial local collection"!
            let optionalOnlyTruncTrue = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":1000," +
                "\"details\":{\"truncated\":true,\"warnings\":[\"missing_optional_tokens\"]," +
                "\"stores\":{\"found\":2,\"scanned\":2,\"failed\":0},\"totals\":{\"tokens\":5000,\"calls\":10}}}"
            ))
            let optSummary = classifyCollectionWarnings(optionalOnlyTruncTrue)
            expect(!optSummary.isPartialCollection && optSummary.isOptionalTokensOnly,
                   "Blind Spot #3: missing_optional_tokens-only suppresses partial-collection alarm even if truncated==true")
            expect(optSummary.bannerText == nil && optSummary.sectionNoticeText == nil && optSummary.menuBarFragment == nil,
                   "optional-only emits no partial banner, section notice, or menubar partial fragment")

            let optPres = menuBarPresentation(
                record: optionalOnlyTruncTrue, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(!optPres.help.contains("Partial local collection") && !optPres.accessibilityLabel.contains("partial local collection"),
                   "optional-only does NOT alarm menubar help or AX, got '\(optPres.help)'")

            let optReceipt = formatUsageReceipt(optionalOnlyTruncTrue, loadState: .success, launchScope: .appDefaultRoot, now: fixedNow)
            expect(optReceipt.contains("Status: complete collection") && !optReceipt.contains("partial collection"),
                   "optional-only receipt reports complete collection, not partial")

            // 3. Legacy collector (truncated: true, warnings: nil, stores: nil) stays partial with generalized copy
            let legacyTrunc = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"truncated\":true,\"totals\":{\"tokens\":500,\"calls\":5}}}"
            ))
            let legSummary = classifyCollectionWarnings(legacyTrunc)
            expect(legSummary.isPartialCollection && !legSummary.isOptionalTokensOnly,
                   "legacy truncated==true without warnings remains partial collection")
            expect(legSummary.bannerText == "Partial local collection — some stores or activity may be omitted.",
                   "legacy banner uses generalized copy, got '\(legSummary.bannerText ?? "nil")'")

            // 4. Failed store count alone (even with truncated: false, warnings: []) triggers partial collection
            let failedStoreOnly = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"truncated\":false,\"warnings\":[],\"stores\":{\"found\":3,\"scanned\":2,\"failed\":1}}}"
            ))
            let fsSummary = classifyCollectionWarnings(failedStoreOnly)
            expect(fsSummary.isPartialCollection && fsSummary.bannerText?.contains("1 of 3 stores unreadable") == true,
                   "stores.failed > 0 triggers partial collection even if warnings empty")

            // 5. UsageModel classifies hasLocalStats=false + missing_optional_tokens-only as .noData (not .unreadable),
            //    while hasLocalStats=false + store_unreadable stays .unreadable
            let mOptEmpty = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                    "\"details\":{\"truncated\":false,\"warnings\":[\"missing_optional_tokens\"],\"stores\":{\"found\":1,\"scanned\":1,\"failed\":0}}}"
                )), elapsed: 0.01)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(mOptEmpty)
            expect(mOptEmpty.loadState == .noData, "hasLocalStats=false + optional-only warning → .noData, got \(mOptEmpty.loadState)")

            let mStoreFailed = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                    "\"details\":{\"truncated\":true,\"warnings\":[\"store_unreadable\"],\"stores\":{\"found\":1,\"scanned\":0,\"failed\":1}}}"
                )), elapsed: 0.01)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(mStoreFailed)
            if case .unreadable = mStoreFailed.loadState { expect(true, "hasLocalStats=false + store_unreadable → .unreadable") }
            else { expect(false, "expected .unreadable for failed store, got \(mStoreFailed.loadState)") }

            // 6. All 14 stable warning codes produce non-empty human labels
            let allCodes = [
                "store_unreadable", "sqlite_error", "sqlite_budget_exceeded", "usage_rows_capped",
                "session_days_capped", "model_buckets_folded", "provider_buckets_folded",
                "task_buckets_folded", "payload_truncated", "missing_core_tokens",
                "missing_optional_tokens", "corrupt_counter", "counter_saturated", "invalid_timestamp",
            ]
            for code in allCodes {
                let lbl = collectionWarningLabel(code)
                expect(!lbl.isEmpty && !lbl.contains("_"), "warning code '\(code)' maps to readable label '\(lbl)'")
            }
        }

        print("Tier 2 (#6.12 + #5.8): per-provider actualUsd decoding, resolution, display, tooltip, and AX")
        do {
            // Canonical payload with actual-only, both actual+estimated, estimated-only, and nil-both providers
            let rec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{" +
                "\"openrouter\":{\"tokens\":50000,\"estimatedCostUsd\":null,\"actualCostUsd\":1.25}," +
                "\"anthropic\":{\"tokens\":20000,\"estimatedCostUsd\":0.50,\"actualCostUsd\":0.42}," +
                "\"nous\":{\"tokens\":10000,\"estimatedCostUsd\":0.30}," +
                "\"local\":{\"tokens\":5000,\"estimatedCostUsd\":null}" +
                "}," +
                "\"details\":{\"providerKeySpace\":\"canonical\",\"providers\":{" +
                "\"openrouter\":{\"tokens\":50000,\"estimatedUsd\":null,\"actualUsd\":1.25}," +
                "\"anthropic\":{\"tokens\":20000,\"estimatedUsd\":0.50,\"actualUsd\":0.42}," +
                "\"nous\":{\"tokens\":10000,\"estimatedUsd\":0.30,\"actualUsd\":null}," +
                "\"local\":{\"tokens\":5000,\"estimatedUsd\":null,\"actualUsd\":null}" +
                "}}}"
            ))
            expect(rec.providerUsage?["openrouter"]?.estimatedCostUsd == nil, "ProviderUsage handles null estimatedCostUsd")
            expect(rec.providerUsage?["openrouter"]?.actualCostUsd == 1.25, "ProviderUsage decodes additive actualCostUsd")
            expect(rec.providerUsage?["nous"]?.actualCostUsd == nil, "ProviderUsage tolerates omitted actualCostUsd")

            // Breakdown resolution
            let orBreak = resolveProviderCostBreakdown(rec: rec, providerName: "openrouter", usage: rec.providerUsage!["openrouter"]!)
            expect(orBreak == ProviderCostBreakdown(estimatedUsd: nil, actualUsd: 1.25),
                   "openrouter resolves actualUsd=1.25, estimatedUsd=nil")
            let anBreak = resolveProviderCostBreakdown(rec: rec, providerName: "anthropic", usage: rec.providerUsage!["anthropic"]!)
            expect(anBreak == ProviderCostBreakdown(estimatedUsd: 0.50, actualUsd: 0.42),
                   "anthropic resolves both actualUsd=0.42 and estimatedUsd=0.50 separately")

            // Display + tooltip (never sums actual + estimated!)
            let orDisp = providerCostDisplay(estimatedUsd: orBreak.estimatedUsd, actualUsd: orBreak.actualUsd)
            expect(orDisp.value == "$1.25" && orDisp.sublabel == "actual" && orDisp.help.contains("Recorded actual: $1.25"),
                   "actual-only provider renders $1.25 (actual) with actual tooltip, got '\(orDisp)'")

            let anDisp = providerCostDisplay(estimatedUsd: anBreak.estimatedUsd, actualUsd: anBreak.actualUsd)
            expect(anDisp.value == "$0.42" && anDisp.sublabel == "actual",
                   "both-present provider shows actual $0.42 with 'actual' sublabel, got '\(anDisp.value)' / '\(anDisp.sublabel ?? "nil")'")
            expect(anDisp.help.contains("Recorded actual: $0.42") && anDisp.help.contains("recorded estimate: $0.50") && anDisp.help.contains("do not sum"),
                   "both-present tooltip discloses both actual & estimated as separate facts, got '\(anDisp.help)'")

            let nousDisp = providerCostDisplay(estimatedUsd: 0.30, actualUsd: nil)
            expect(nousDisp.value == "$0.30" && nousDisp.sublabel == nil && nousDisp.help.contains("Recorded estimate: $0.30"),
                   "estimated-only provider stays unchanged, got '\(nousDisp)'")

            let localDisp = providerCostDisplay(estimatedUsd: nil, actualUsd: nil)
            expect(localDisp.value == "—" && localDisp.sublabel == nil && localDisp.help.contains("not zero"),
                   "nil-both provider renders em dash with not-zero help")

            // VoiceOver AX summary
            let orAx = formatProviderAccessibilitySummary(
                providerName: "openrouter", usage: rec.providerUsage!["openrouter"]!,
                costUsd: orBreak.estimatedUsd, actualUsd: orBreak.actualUsd
            )
            expect(orAx == "OpenRouter, 50,000 tokens, Actual cost $1.25",
                   "actual-only AX announces Actual cost, got '\(orAx)'")

            let anAx = formatProviderAccessibilitySummary(
                providerName: "anthropic", usage: rec.providerUsage!["anthropic"]!,
                costUsd: anBreak.estimatedUsd, actualUsd: anBreak.actualUsd
            )
            expect(anAx == "Anthropic, 20,000 tokens, Actual cost $0.42, Estimated cost $0.50",
                   "both-present AX announces both actual and estimated separately, got '\(anAx)'")

            // Legacy fallback when details.providers is absent uses ProviderUsage.actualCostUsd
            let legacyOnlyActual = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{\"openrouter\":{\"tokens\":100,\"estimatedCostUsd\":null,\"actualCostUsd\":0.75}}}"
            ))
            expect(resolveProviderActualCost(rec: legacyOnlyActual, providerName: "openrouter", legacyActualCost: 0.75) == 0.75,
                   "when details.providers absent, resolveProviderActualCost falls back to ProviderUsage.actualCostUsd")

            // Legacy colliding detail keys sum actualUsd deterministically
            let longA = String(repeating: "x", count: 40) + "-1"
            let longB = String(repeating: "x", count: 40) + "-2"
            let prefix = String(repeating: "x", count: 32)
            let collidingActual = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"details\":{\"providers\":{\"\(longA)\":{\"actualUsd\":0.10},\"\(longB)\":{\"actualUsd\":0.20}}}}"
            ))
            expect(abs((resolveProviderActualCost(rec: collidingActual, providerName: prefix, legacyActualCost: nil) ?? -1) - 0.30) < 1e-9,
                   "legacy colliding detail keys sum actualUsd")
        }

        print("Tier 2 (Blind Spot #1): expired-quota retention across empty accounts refresh vs unexpired clear & scope change")
        do {
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let expiredSnap = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: now.timeIntervalSince1970 - 700, expiresAt: now.timeIntervalSince1970 - 10,
                source: "hermes-account-usage", plan: "Pro", windows: [], available: true,
                status: "observed", accessStatus: "allowed", remainingUsd: 5.0, currency: "USD"
            )
            let freshSnap = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: now.timeIntervalSince1970 - 10, expiresAt: now.timeIntervalSince1970 + 590,
                source: "hermes-account-usage", plan: "Pro", windows: [], available: true,
                status: "observed", accessStatus: "allowed", remainingUsd: 4.5, currency: "USD"
            )

            // Pure helper unit matrix
            let retained = mergeRetainedAccounts(
                previous: [expiredSnap], previousScope: .appDefaultRoot,
                incoming: [], incomingScope: .appDefaultRoot, now: now
            )
            expect(retained.count == 1 && retained.first?.provider == "nous",
                   "same scope + all previous expired + incoming [] → retains expired snapshots")

            let clearedScope = mergeRetainedAccounts(
                previous: [expiredSnap], previousScope: .appDefaultRoot,
                incoming: [], incomingScope: .inheritedHermesHome, now: now
            )
            expect(clearedScope.isEmpty,
                   "different launchScope + incoming [] → clears even if previous were expired")

            let clearedFresh = mergeRetainedAccounts(
                previous: [freshSnap], previousScope: .appDefaultRoot,
                incoming: [], incomingScope: .appDefaultRoot, now: now
            )
            expect(clearedFresh.isEmpty,
                   "same scope + previous fresh + incoming [] → clears (removed on disk)")

            let clearedMixed = mergeRetainedAccounts(
                previous: [expiredSnap, freshSnap], previousScope: .appDefaultRoot,
                incoming: [], incomingScope: .appDefaultRoot, now: now
            )
            expect(clearedMixed.isEmpty,
                   "same scope + mixed expired/fresh + incoming [] → clears (not all expired)")

            let replaced = mergeRetainedAccounts(
                previous: [expiredSnap], previousScope: .appDefaultRoot,
                incoming: [freshSnap], incomingScope: .appDefaultRoot, now: now
            )
            expect(replaced.count == 1 && replaced.first?.remainingUsd == 4.5,
                   "fresh incoming snapshot replaces retained expired snapshot")

            // Live UsageModel lifecycle: expired survives empty refresh, then replaced by fresh
            let liveNow = Int(Date().timeIntervalSince1970)
            let expiredJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":100,\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\"," +
                "\"accountSelection\":\"auto\",\"fetchedAt\":\(liveNow - 700),\"expiresAt\":\(liveNow - 10)," +
                "\"source\":\"test\",\"plan\":\"Pro\",\"windows\":[],\"available\":true,\"status\":\"observed\"," +
                "\"accessStatus\":\"allowed\",\"remainingUsd\":5.0,\"currency\":\"USD\"}]}"
            let emptyAcctsJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":120,\"accounts\":[]}"
            let freshJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":130,\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\"," +
                "\"accountSelection\":\"auto\",\"fetchedAt\":\(liveNow),\"expiresAt\":\(liveNow + 600)," +
                "\"source\":\"test\",\"plan\":\"Pro\",\"windows\":[],\"available\":true,\"status\":\"observed\"," +
                "\"accessStatus\":\"allowed\",\"remainingUsd\":4.25,\"currency\":\"USD\"}]}"

            let mRetain = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(expiredJSON)), elapsed: 0.01),
                    CollectorOutcome(kind: .success(jsonData(emptyAcctsJSON)), elapsed: 0.01),
                    CollectorOutcome(kind: .success(jsonData(freshJSON)), elapsed: 0.01),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5, launchScope: .appDefaultRoot)
            }
            _ = await drainModel(mRetain)
            expect(mRetain.effectiveAccounts.count == 1 && !isSnapshotFresh(mRetain.effectiveAccounts[0]),
                   "initial load holds 1 expired account")

            await MainActor.run { mRetain.refresh() }
            _ = await drainModel(mRetain)
            expect(mRetain.record?.todayTotalTokens == 120, "local stats updated on empty-accounts refresh")
            expect(mRetain.effectiveAccounts.count == 1 && !isSnapshotFresh(mRetain.effectiveAccounts[0]),
                   "Blind Spot #1: expired account survives empty-accounts refresh (keeps 'Quota snapshots expired' UX)")

            // Scope change clears retained expired accounts
            await MainActor.run {
                mRetain.applyAccountSnapshotUpdate([], skippedCount: 0, scope: .inheritedHermesHome)
            }
            expect(mRetain.effectiveAccounts.isEmpty, "scope change clears retained expired accounts")

            // Fresh refresh restores fresh account
            await MainActor.run { mRetain.refresh() }
            _ = await drainModel(mRetain)
            expect(mRetain.effectiveAccounts.count == 1 && isSnapshotFresh(mRetain.effectiveAccounts[0]) && mRetain.effectiveAccounts[0].remainingUsd == 4.25,
                   "fresh snapshot replaces expired/cleared accounts cleanly")

            // Live UsageModel lifecycle: unexpired account removed on disk clears cleanly
            let mFreshDrop = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(freshJSON)), elapsed: 0.01),
                    CollectorOutcome(kind: .success(jsonData(emptyAcctsJSON)), elapsed: 0.01),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5, launchScope: .appDefaultRoot)
            }
            _ = await drainModel(mFreshDrop)
            expect(mFreshDrop.effectiveAccounts.count == 1 && isSnapshotFresh(mFreshDrop.effectiveAccounts[0]),
                   "initial load holds 1 fresh account")
            await MainActor.run { mFreshDrop.refresh() }
            _ = await drainModel(mFreshDrop)
            expect(mFreshDrop.effectiveAccounts.isEmpty,
                   "unexpired account removed on disk clears to empty array on refresh")
        }

        print("Tier 2 (#5.2): lossy per-element AccountSnapshot decoding isolates malformed entries")
        do {
            let liveNow = Int(Date().timeIntervalSince1970)
            let validNous = "{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\"," +
                "\"accountSelection\":\"auto\",\"fetchedAt\":\(liveNow - 10),\"expiresAt\":\(liveNow + 590)," +
                "\"source\":\"hermes-account-usage\",\"plan\":\"Pro\",\"windows\":[]," +
                "\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\"," +
                "\"remainingUsd\":7.50,\"currency\":\"USD\"}"
            let malformedAcct = "{\"schemaVersion\":1,\"provider\":\"anthropic\",\"plan\":null,\"windows\":\"bad\"}"

            let mixedJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":12345,\"details\":{\"totals\":{\"tokens\":99999,\"calls\":42,\"estimatedUsd\":1.23}}," +
                "\"accounts\":[\(malformedAcct),\(validNous)]}"

            let decoded = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(mixedJSON))
            expect(decoded != nil, "UsageRecord with 1 malformed + 1 valid account decodes cleanly")
            expect(decoded?.todayTotalTokens == 12345 && decoded?.details?.totals?.tokens == 99999,
                   "all local token stats stay 100% intact despite malformed account")
            expect(decoded?.accounts?.count == 1 && decoded?.accounts?.first?.provider == "nous" && decoded?.accounts?.first?.remainingUsd == 7.50,
                   "valid account preserved cleanly")
            expect(decoded?.skippedAccountCount == 1, "skippedAccountCount == 1, got \(decoded?.skippedAccountCount ?? -1)")

            // Multiple malformed shapes (primitive, null, missing required fields) + non-array accounts
            let multiMalformed =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":777,\"accounts\":[\"bad\",null,123,\(validNous),{\"provider\":\"x\"}]}"
            let decodedMulti = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(multiMalformed))
            expect(decodedMulti?.todayTotalTokens == 777 && decodedMulti?.accounts?.count == 1 && decodedMulti?.skippedAccountCount == 4,
                   "skips string/null/number/partial-object entries without losing valid account or local stats (skipped=\(decodedMulti?.skippedAccountCount ?? -1))")

            let nonArrayAccounts =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":888,\"accounts\":{\"unexpected\":true}}"
            let decodedNonArr = try? JSONDecoder().decode(UsageRecord.self, from: jsonData(nonArrayAccounts))
            expect(decodedNonArr?.todayTotalTokens == 888 && decodedNonArr?.accounts?.isEmpty == true && decodedNonArr?.skippedAccountCount == 1,
                   "non-array accounts field preserves local stats and records skippedAccountCount == 1")

            let cleanAccounts = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"accounts\":[\(validNous)]}"
            ))
            expect(cleanAccounts.skippedAccountCount == 0, "clean accounts record has skippedAccountCount == 0")

            // QuotaFallbackEnvelope also decodes accounts lossily when local integer overflows Int64
            let overflowWithMixed =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":9223372036854775808,\"accounts\":[\(malformedAcct),\(validNous)]}"
            let mFallback = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(overflowWithMixed)), elapsed: 0.01)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(mFallback)
            expect(mFallback.effectiveAccounts.count == 1 && mFallback.effectiveAccounts.first?.provider == "nous",
                   "QuotaFallbackEnvelope preserves valid account alongside malformed entry")
            expect(mFallback.skippedAccountCount == 1,
                   "QuotaFallbackEnvelope records skippedAccountCount == 1 on UsageModel, got \(mFallback.skippedAccountCount)")

            // Live UsageModel with mixed accounts keeps local stats .success + surfaces skippedAccountCount
            let mMixed = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(mixedJSON)), elapsed: 0.01)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(mMixed)
            expect(mMixed.loadState == .success && mMixed.record?.todayTotalTokens == 12345,
                   "UsageModel reaches .success with intact local stats despite 1 malformed account")
            expect(mMixed.effectiveAccounts.count == 1 && mMixed.skippedAccountCount == 1,
                   "UsageModel retains valid account and exposes skippedAccountCount == 1")

            // Diagnostic text, accountsSection routing, and non-blocking menubar note
            expect(skippedAccountsDiagnosticText(0) == nil, "0 skipped → nil diagnostic")
            expect(skippedAccountsDiagnosticText(1) == "Skipped 1 unreadable account quota snapshot (schema mismatch).",
                   "1 skipped singular diagnostic")
            expect(skippedAccountsDiagnosticText(2) == "Skipped 2 unreadable account quota snapshots (schema mismatch).",
                   "2 skipped plural diagnostic")
            expect(shouldShowAccountsSection(loadState: .noData, record: nil, accounts: [], skippedAccountCount: 1),
                   "shouldShowAccountsSection stays true when skippedAccountCount > 0 so drift isn't silent")

            let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
            let skipPres = menuBarPresentation(
                record: decoded, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot,
                skippedAccountCount: 1, now: fixedNow
            )
            expect(skipPres.symbolName == "exclamationmark.triangle.fill",
                   "skipped account diagnostic surfaces warning icon in menu bar")
            expect(skipPres.help.contains("Skipped 1 unreadable quota snapshot") && skipPres.accessibilityLabel.contains("skipped 1 unreadable quota snapshot"),
                   "menubar help and AX surface non-blocking skipped-snapshot note, got '\(skipPres.help)'")
        }

        // ---- Tier 3 Swift UI, Formatting, Sorting, Trend, Signals & Comprehensive Fixture Tests ----

        print("Tier 3 (#5.16): compactTokensFloor B band boundaries and Int.max safety")
        do {
            expect(compactTokensFloor(999_999_999) == "999.9M",
                   "floor(999,999,999) → 999.9M, got '\(compactTokensFloor(999_999_999))'")
            expect(compactTokensFloor(1_000_000_000) == "1.0B",
                   "floor(1,000,000,000) → 1.0B, got '\(compactTokensFloor(1_000_000_000))'")
            expect(compactTokensFloor(1_599_999_999) == "1.5B",
                   "floor(1,599,999,999) → 1.5B (true lower bound, never 1.6B), got '\(compactTokensFloor(1_599_999_999))'")
            expect(compactTokensFloor(Int.max) == "9223372036.8B",
                   "floor(Int.max) never overflows, got '\(compactTokensFloor(Int.max))'")
            let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
            let bRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"todayTotalTokens\":1599999999,\"todayTokensPartial\":true}"
            ))
            let bPres = menuBarPresentation(
                record: bRec, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: fixedNow, updatedAt: fixedNow, launchScope: .appDefaultRoot, now: fixedNow
            )
            expect(bPres.statusText == "≥ 1.5B" && bPres.accessibilityLabel.contains("1,599,999,999 tokens"),
                   "menubar uses B band floor with exact AX count, got '\(bPres.statusText)' / '\(bPres.accessibilityLabel)'")
        }

        print("Tier 3 (#5.17): shortName collision disambiguation")
        do {
            let names = disambiguatedModelNames([
                "anthropic/claude-sonnet-4",
                "openrouter/claude-sonnet-4",
                "openai/gpt-5",
                "deepseek/deepseek-r1",
            ])
            expect(names["anthropic/claude-sonnet-4"] == "anthropic/claude-sonnet-4",
                   "colliding anthropic prefix preserved, got '\(names["anthropic/claude-sonnet-4"] ?? "nil")'")
            expect(names["openrouter/claude-sonnet-4"] == "openrouter/claude-sonnet-4",
                   "colliding openrouter prefix preserved, got '\(names["openrouter/claude-sonnet-4"] ?? "nil")'")
            expect(names["openai/gpt-5"] == "gpt-5",
                   "unique openai model keeps short name, got '\(names["openai/gpt-5"] ?? "nil")'")
            expect(names["deepseek/deepseek-r1"] == "deepseek-r1",
                   "unique deepseek model keeps short name, got '\(names["deepseek/deepseek-r1"] ?? "nil")'")

            // Bare ID colliding with prefixed ID
            let bareCollision = disambiguatedModelNames(["claude-sonnet-4", "anthropic/claude-sonnet-4"])
            expect(bareCollision["claude-sonnet-4"] == "claude-sonnet-4" && bareCollision["anthropic/claude-sonnet-4"] == "anthropic/claude-sonnet-4",
                   "bare vs prefixed collision preserves prefix on prefixed entry")

            // Duplicate identical IDs do NOT false-collide
            let dupSame = disambiguatedModelNames(["openai/gpt-5", "openai/gpt-5"])
            expect(dupSame["openai/gpt-5"] == "gpt-5", "duplicate identical IDs stay shortened")
        }

        print("Tier 3 (#5.17): sortedModelEntries pins 'other' last + collapsed hidden-models subtotal + sortedProviderEntries nil-after-0")
        do {
            let modelRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{" +
                "\"other\":{\"inputTokens\":9999999,\"outputTokens\":1,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0}," +
                "\"m1\":{\"inputTokens\":1000,\"outputTokens\":0,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0}," +
                "\"m2\":{\"inputTokens\":500,\"outputTokens\":0,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0}," +
                "\"mNil\":{}" +
                "}}"
            ))
            let sorted = sortedModelEntries(modelRec)
            expect(sorted.map(\.0) == ["m1", "m2", "mNil", "other"],
                   "sortedModelEntries pins 'other' last even when largest and behind all-nil model, got \(sorted.map(\.0))")

            // Collapsed toggle: <= 8 models returns nil
            expect(collapsedModelsToggleDisplay(allRows: sorted, modelUsage: modelRec.modelUsage) == nil,
                   "collapsedModelsToggleDisplay returns nil when total <= 8")

            // Collapsed toggle: 10 models (2 hidden) — exact hidden sum
            var tenModels: [String: ModelUsage] = [:]
            for i in 1...10 {
                let tok = (11 - i) * 1000
                tenModels["m\(String(format: "%02d", i))"] = ModelUsage(
                    inputTokens: tok, outputTokens: 0, cacheReadInputTokens: 0, cacheCreationInputTokens: 0
                )
            }
            let tenRec = try! JSONDecoder().decode(UsageRecord.self, from: JSONEncoder().encode(
                ["modelUsage": tenModels]
            ))
            let tenSorted = sortedModelEntries(tenRec)
            let toggleExact = collapsedModelsToggleDisplay(allRows: tenSorted, modelUsage: tenRec.modelUsage)
            // Hidden are m09 (2000) + m10 (1000) = 3000 -> "3.0k"
            expect(toggleExact?.label == "Show all models (10) · 3.0k hidden",
                   "collapsed toggle shows exact hidden subtotal, got '\(toggleExact?.label ?? "nil")'")
            expect(toggleExact?.help.contains("3,000 tokens") == true && toggleExact?.accessibilityLabel.contains("3,000 tokens") == true,
                   "collapsed toggle help and AX carry exact hidden count")

            // Collapsed toggle: partial hidden model uses floor + ≥
            tenModels["m09"] = ModelUsage(inputTokens: 1599, outputTokens: nil, cacheReadInputTokens: nil, cacheCreationInputTokens: nil)
            tenModels["m10"] = ModelUsage(inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0, cacheCreationInputTokens: 0)
            let partialTenRec = try! JSONDecoder().decode(UsageRecord.self, from: JSONEncoder().encode(
                ["modelUsage": tenModels]
            ))
            let partialToggle = collapsedModelsToggleDisplay(allRows: sortedModelEntries(partialTenRec), modelUsage: partialTenRec.modelUsage)
            expect(partialToggle?.label == "Show all models (10) · ≥ 1.5k hidden",
                   "partial hidden models floor with ≥, got '\(partialToggle?.label ?? "nil")'")
            expect(partialToggle?.help.contains("at least 1,599 tokens") == true,
                   "partial hidden toggle help carries exact floor")

            // Collapsed toggle: all hidden unobserved (nil) -> "— hidden" with saturated vs non-saturated help
            tenModels["m09"] = ModelUsage(inputTokens: nil, outputTokens: nil, cacheReadInputTokens: nil, cacheCreationInputTokens: nil)
            tenModels["m10"] = ModelUsage(inputTokens: nil, outputTokens: nil, cacheReadInputTokens: nil, cacheCreationInputTokens: nil)
            let nilTenRec = try! JSONDecoder().decode(UsageRecord.self, from: JSONEncoder().encode(
                ["modelUsage": tenModels]
            ))
            let nilToggle = collapsedModelsToggleDisplay(allRows: sortedModelEntries(nilTenRec), modelUsage: nilTenRec.modelUsage, saturated: false)
            expect(nilToggle?.label == "Show all models (10) · — hidden" && nilToggle?.help.contains("not zero") == true,
                   "all-nil hidden models render '— hidden' with not-zero help, got '\(nilToggle?.label ?? "nil")'")
            let satNilToggle = collapsedModelsToggleDisplay(allRows: sortedModelEntries(nilTenRec), modelUsage: nilTenRec.modelUsage, saturated: true)
            expect(satNilToggle?.help.contains("64-bit") == true, "saturated all-nil hidden toggle notes 64-bit limit")

            // sortedProviderEntries: observed positive -> observed 0 -> nil tokens
            let provRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{" +
                "\"aaa-nil\":{\"tokens\":null}," +
                "\"zzz-zero\":{\"tokens\":0}," +
                "\"bbb-zero\":{\"tokens\":0}," +
                "\"ccc-pos\":{\"tokens\":500}" +
                "}}"
            ))
            let sortedProvs = sortedProviderEntries(provRec)
            expect(sortedProvs.map(\.0) == ["ccc-pos", "bbb-zero", "zzz-zero", "aaa-nil"],
                   "sortedProviderEntries sorts nil tokens AFTER observed 0, got \(sortedProvs.map(\.0))")
        }

        print("Tier 3 (#5.17): WeekBars 0 vs nil vs positive state")
        do {
            let posDay = RecentDay(date: "2026-10-19", messageCount: 1599, partial: false)
            let partialDay = RecentDay(date: "2026-10-20", messageCount: 1599, partial: true)
            let zeroDay = RecentDay(date: "2026-10-15", messageCount: 0, partial: false)
            let nilDay = RecentDay(date: "2026-10-16", messageCount: nil, partial: nil)
            expect(weekBarState(posDay) == .positive(1599), "positive day → .positive(1599)")
            expect(weekBarState(zeroDay) == .observedZero, "observed 0 day → .observedZero")
            expect(weekBarState(nilDay) == .missing, "missing nil day → .missing")
            expect(weekBarState(zeroDay) != weekBarState(nilDay), "0 and nil have distinct WeekBarState")
            expect(weekBarTopLabel(posDay) == "1.6k", "positive day top label uses compactTokens")
            expect(weekBarTopLabel(partialDay) == "≥ 1.5k", "partial day top label uses floor + ≥")
            expect(weekBarTopLabel(zeroDay) == "0", "observed 0 top label is '0'")
            expect(weekBarTopLabel(nilDay) == "—", "missing nil top label is '—'")
        }

        print("Tier 3 (#5.14): 7-day subtotal + daily average and stale weekSectionHeader")
        do {
            let cal = Calendar.current
            var comps = DateComponents(); comps.year = 2026; comps.month = 10; comps.day = 20; comps.hour = 12
            let oct20 = cal.date(from: comps)!

            let exactDays = [
                RecentDay(date: "2026-10-14", messageCount: 1000),
                RecentDay(date: "2026-10-15", messageCount: 2000),
                RecentDay(date: "2026-10-16", messageCount: 0),
                RecentDay(date: "2026-10-17", messageCount: 3000),
                RecentDay(date: "2026-10-18", messageCount: 4000),
                RecentDay(date: "2026-10-19", messageCount: 1000),
                RecentDay(date: "2026-10-20", messageCount: 3000),
            ]
            // Sum = 14,000 across 7 observed days -> avg = 2,000/day
            let exactSum = weekSummary(days: exactDays)!
            expect(exactSum.totalTokens == 14_000 && exactSum.dailyAverage == 2_000 && exactSum.observedDays == 7 && exactSum.missingDays == 0,
                   "exact 7-day summary computes total 14,000 and avg 2,000")
            expect(exactSum.displayText == "7d total 14k · Avg 2.0k/day",
                   "exact displayText, got '\(exactSum.displayText)'")
            expect(exactSum.help.contains("14,000 tokens") && exactSum.help.contains("2,000 tokens/day across 7 observed days"),
                   "exact help carries exact counts, got '\(exactSum.help)'")

            // Missing nil days: NEVER counted as zero in average denominator; subtotal floored with ≥
            let withNilDays = [
                RecentDay(date: "2026-10-14", messageCount: 1000),
                RecentDay(date: "2026-10-15", messageCount: nil),
                RecentDay(date: "2026-10-16", messageCount: 2000),
                RecentDay(date: "2026-10-17", messageCount: nil),
                RecentDay(date: "2026-10-18", messageCount: 3000),
                RecentDay(date: "2026-10-19", messageCount: 4000),
                RecentDay(date: "2026-10-20", messageCount: 5000),
            ]
            // 5 observed days sum = 15,000 -> avg = 3,000/day (NOT 15,000/7 = 2,143!)
            let nilSum = weekSummary(days: withNilDays)!
            expect(nilSum.totalTokens == 15_000 && nilSum.dailyAverage == 3_000 && nilSum.observedDays == 5 && nilSum.missingDays == 2,
                   "nil days excluded from average denominator (avg=3,000 across 5d, not 7d)")
            expect(nilSum.displayText == "7d total ≥ 15k · Avg 3.0k/day (5d)",
                   "missing-day summary qualifies total with ≥ and labels (5d), got '\(nilSum.displayText)'")
            expect(nilSum.help.contains("not counted as zero") && nilSum.accessibilityLabel.contains("not counted as zero"),
                   "missing-day help and AX explain nil days are not counted as zero")

            // Partial observed day: floors both total and daily average with ≥
            let partialDays = [
                RecentDay(date: "2026-10-19", messageCount: 0),
                RecentDay(date: "2026-10-20", messageCount: 1599, partial: true),
            ]
            let partSum = weekSummary(days: partialDays)!
            expect(partSum.hasPartialDay && partSum.dailyAverage == 799,
                   "partial day floors avg to 799 (1599 / 2), got \(partSum.dailyAverage ?? -1)")
            expect(partSum.displayText == "7d total ≥ 1.5k · Avg ≥ 799/day",
                   "partial day floors both subtotal and avg with ≥, got '\(partSum.displayText)'")
            expect(partSum.help.contains("at least 1,599 tokens") && partSum.help.contains("at least 799 tokens/day"),
                   "partial help carries exact floored counts, got '\(partSum.help)'")

            // All-nil days (saturated vs non-saturated) + empty array
            let allNilDays = [RecentDay(date: "2026-10-19", messageCount: nil), RecentDay(date: "2026-10-20", messageCount: nil)]
            let allNilSum = weekSummary(days: allNilDays, saturated: false)!
            expect(allNilSum.totalTokens == nil && allNilSum.displayText == "7d total — · Avg —/day" && allNilSum.help.contains("unavailable"),
                   "all-nil days render em dashes without fabricating zero")
            let satAllNilSum = weekSummary(days: allNilDays, saturated: true)!
            expect(satAllNilSum.help.contains("64-bit"), "saturated all-nil week summary notes 64-bit limit")
            expect(weekSummary(days: []) == nil, "empty recentDays → nil summary")

            // Stale weekSectionHeader
            expect(weekSectionHeader(days: exactDays, isDayStale: false, accountingDate: oct20, updatedAt: oct20) == "Last 7 days — estimated tokens",
                   "fresh weekSectionHeader stays 'Last 7 days — estimated tokens'")
            expect(weekSectionHeader(days: exactDays, isDayStale: true, accountingDate: oct20, updatedAt: oct20) == "7 days ending 2026-10-20 — estimated tokens",
                   "stale weekSectionHeader qualifies with latest recentDay date")
            expect(weekSectionHeader(days: nil, isDayStale: true, accountingDate: oct20, updatedAt: nil) == "7 days ending 2026-10-20 — estimated tokens",
                   "stale weekSectionHeader falls back to accountingDate when days absent")
            expect(weekSectionHeader(days: nil, isDayStale: true, accountingDate: nil, updatedAt: nil) == "Last 7 days (stale) — estimated tokens",
                   "stale weekSectionHeader falls back to '(stale)' when no date available")
        }

        print("Tier 3 (#5.8): cacheRead/cacheWrite + hit %, subscriptionTokens, activeDays, Totals.reasoning in receipt, ModelUsage.reasoningTokens")
        do {
            // Cache read + write + hit %
            let cacheRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"activeDays\":14,\"totalSessions\":32,\"totalPrompts\":412," +
                "\"providerUsage\":{\"anthropic\":{\"tokens\":1000000,\"subscriptionTokens\":750000,\"estimatedCostUsd\":0.0}}," +
                "\"details\":{\"totals\":{\"tokens\":1000000,\"calls\":50,\"reasoning\":25000,\"cacheRead\":450000,\"cacheWrite\":120000,\"estimatedUsd\":0.0}}}"
            ))
            expect(cacheRec.details?.totals?.cacheWrite == 120_000, "Totals.cacheWrite decoded")
            let cacheSum = aggregateCacheSummary(cacheRec)!
            expect(cacheSum.cacheRead == 450_000 && cacheSum.cacheWrite == 120_000 && cacheSum.hitPercent == 45.0,
                   "aggregateCacheSummary computes 45% hit rate and preserves cacheWrite")
            expect(cacheSum.rowLabel == "Cache" && cacheSum.displayValue == "450k (45%) · 120k write",
                   "cache displayValue combines read + hit% + write, got '\(cacheSum.displayValue)'")
            expect(cacheSum.help.contains("450,000 cache-read tokens") && cacheSum.help.contains("120,000 cache-write tokens"),
                   "cache help carries exact counts (A8), got '\(cacheSum.help)'")

            // Cache write only, cache read > total guard, zero cache returns nil
            let writeOnlyRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"tokens\":500000,\"cacheRead\":0,\"cacheWrite\":50000}}}"
            ))
            let writeOnly = aggregateCacheSummary(writeOnlyRec)!
            expect(writeOnly.rowLabel == "Cache write" && writeOnly.displayValue == "50k" && writeOnly.hitPercent == nil,
                   "write-only cache summary renders cleanly, got '\(writeOnly.rowLabel): \(writeOnly.displayValue)'")
            let bogusRatioRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"tokens\":100,\"cacheRead\":500}}}"
            ))
            expect(aggregateCacheSummary(bogusRatioRec)?.hitPercent == nil,
                   "cacheRead > totals.tokens omits impossible >100% hit ratio")
            let zeroCacheRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"details\":{\"totals\":{\"tokens\":100,\"cacheRead\":0,\"cacheWrite\":0}}}"
            ))
            expect(aggregateCacheSummary(zeroCacheRec) == nil, "zero cacheRead and cacheWrite → nil")

            // Subscription split (aggregate + per-provider + AX)
            let subSum = aggregateSubscriptionSplit(cacheRec)!
            expect(subSum.subscriptionTokens == 750_000 && subSum.nonSubscriptionTokens == 250_000 && subSum.subscriptionPercent == 75.0,
                   "aggregateSubscriptionSplit computes 750k (75%) + 250k non-sub")
            expect(subSum.displayValue == "750k (75%)", "sub displayValue = '750k (75%)', got '\(subSum.displayValue)'")
            let provSub = providerSubscriptionDisplay(cacheRec.providerUsage!["anthropic"]!)!
            expect(provSub.sublabel == "750k sub" && provSub.helpSuffix.contains("750,000 tokens subscription-included") && provSub.helpSuffix.contains("250,000 tokens non-subscription"),
                   "providerSubscriptionDisplay formats badge and exact split, got '\(provSub)'")
            let provSubAx = formatProviderAccessibilitySummary(
                providerName: "anthropic", usage: cacheRec.providerUsage!["anthropic"]!, costUsd: 0.0
            )
            expect(provSubAx.contains("750,000 tokens subscription-included"),
                   "provider AX includes subscription token split, got '\(provSubAx)'")

            // Activity summary (activeDays / totalSessions / totalPrompts)
            let act = historyActivitySummary(cacheRec)!
            expect(act.text == "14 active days · 32 sessions · 412 prompts",
                   "historyActivitySummary formats plural counts, got '\(act.text)'")
            let singleActRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"activeDays\":1,\"totalSessions\":1,\"totalPrompts\":1}"
            ))
            expect(historyActivitySummary(singleActRec)?.text == "1 active day · 1 session · 1 prompt",
                   "historyActivitySummary handles singular counts")

            // Receipt surfaces Totals.reasoning, Cache, Subscription tokens, and Activity
            let richReceipt = formatUsageReceipt(cacheRec, loadState: .success, launchScope: .appDefaultRoot)
            expect(richReceipt.contains("Total reasoning: 25,000 tokens (aggregate)"),
                   "receipt surfaces Totals.reasoning, got '\(richReceipt)'")
            expect(richReceipt.contains("Cache: 450,000 cache-read tokens (45% of 1,000,000 recorded tokens); 120,000 cache-write tokens"),
                   "receipt surfaces aggregate cache read + hit % + write")
            expect(richReceipt.contains("Subscription tokens: 750,000 tokens subscription-included (75%); 250,000 tokens non-subscription"),
                   "receipt surfaces subscription token split")
            expect(richReceipt.contains("Activity: 14 active days · 32 sessions · 412 prompts"),
                   "receipt surfaces activeDays / sessions / prompts")

            // ModelUsage.reasoningTokens decoding, backwards compat, tooltip, AX
            let muWithReas = try! JSONDecoder().decode(ModelUsage.self, from: jsonData(
                "{\"inputTokens\":1000,\"outputTokens\":500,\"cacheReadInputTokens\":200,\"cacheCreationInputTokens\":100,\"reasoningTokens\":350}"
            ))
            expect(muWithReas.reasoningTokens == 350, "ModelUsage.reasoningTokens decodes")
            expect(muWithReas.checkedTotalTokens == 1800 && !muWithReas.isPartiallyObserved,
                   "reasoningTokens stays additive and does not break checkedTotalTokens or partial status")
            expect(modelComponentsHelp(muWithReas).contains("Reasoning: 350 tokens"),
                   "modelComponentsHelp surfaces reasoningTokens when > 0, got '\(modelComponentsHelp(muWithReas))'")
            let muAx = formatModelAccessibilityLabel(modelName: "claude-sonnet-4", mu: muWithReas)
            expect(muAx.contains(", Reasoning 350"), "formatModelAccessibilityLabel reads mu.reasoningTokens automatically, got '\(muAx)'")

            let muNoReas = try! JSONDecoder().decode(ModelUsage.self, from: jsonData(
                "{\"inputTokens\":1000,\"outputTokens\":500,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0}"
            ))
            expect(muNoReas.reasoningTokens == nil && !modelComponentsHelp(muNoReas).contains("Reasoning:"),
                   "omitted reasoningTokens stays nil and clean (backwards compatible)")
            expect(!formatModelAccessibilityLabel(modelName: "m", mu: muNoReas).contains("Reasoning"),
                   "omitted reasoningTokens omitted from model AX")

            let muPartialReas = ModelUsage(
                inputTokens: 1000, outputTokens: 500, cacheReadInputTokens: 0, cacheCreationInputTokens: 0,
                reasoningTokens: 400, partialComponents: ["reasoningTokens"]
            )
            expect(modelComponentsHelp(muPartialReas).contains("Reasoning: ≥ 400 tokens"),
                   "partial reasoningTokens qualified in tooltip")
            expect(formatModelAccessibilityLabel(modelName: "m", mu: muPartialReas).contains("Reasoning at least 400 (partial)"),
                   "partial reasoningTokens qualified in model AX")
        }

        print("Tier 3 (Fixture): decode and render t9-tier3-comprehensive.json end-to-end")
        do {
            let fixturePath = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent("Fixtures/TotalsChip/t9-tier3-comprehensive.json")
            let comp = try! JSONDecoder().decode(UsageRecord.self, from: Data(contentsOf: fixturePath))
            expect(comp.todayTokensPartial == true && comp.todayTotalTokens == 485_999,
                   "comprehensive fixture decodes partial today tokens")
            expect(todayTokensCellDisplay(comp).value == "≥ 485k",
                   "comprehensive today tile floors to ≥ 485k, got '\(todayTokensCellDisplay(comp).value)'")
            expect(totalsTokensDisplay(comp).value == "≥ 3.6M" && totalsCostChipText(comp) == "≥ $1.50",
                   "comprehensive totals chips floor tokens and cost")

            let warnings = classifyCollectionWarnings(comp)
            expect(warnings.isPartialCollection && comp.details?.stores == StoreCounts(found: 3, scanned: 2, failed: 1),
                   "comprehensive fixture exercises typed warnings + stores")

            let compCache = aggregateCacheSummary(comp)!
            expect(compCache.cacheRead == 1_440_000 && compCache.cacheWrite == 360_000 && compCache.hitPercent == 40.0,
                   "comprehensive fixture cache: 1.44M read (40%) + 360k write")
            let compSub = aggregateSubscriptionSplit(comp)!
            expect(compSub.subscriptionTokens == 1_800_000 && compSub.subscriptionPercent == 50.0,
                   "comprehensive fixture subscription split: 1.8M (50%)")
            expect(aggregateReasoning(comp) == 54_500, "comprehensive fixture aggregate reasoning = 54,500")
            expect(comp.modelUsage?["anthropic/claude-sonnet-4"]?.reasoningTokens == 42_500,
                   "comprehensive fixture per-model reasoningTokens decoded")
            expect(historyActivitySummary(comp)?.text == "14 active days · 32 sessions · 412 prompts",
                   "comprehensive fixture activity summary decoded")

            let compWeek = weekSummary(days: comp.recentDays ?? [])!
            expect(compWeek.observedDays == 6 && compWeek.missingDays == 1 && compWeek.hasPartialDay,
                   "comprehensive fixture exercises observed, 0, nil, and partial recentDays")
            expect(compWeek.displayText == "7d total ≥ 2.0M · Avg ≥ 333k/day (6d)",
                   "comprehensive fixture 7-day summary, got '\(compWeek.displayText)'")

            let compModels = sortedModelEntries(comp)
            expect(compModels.last?.0 == "other", "comprehensive fixture pins 'other' last in models")
            let compModelLabels = disambiguatedModelNames(compModels.map(\.0))
            expect(compModelLabels["anthropic/claude-sonnet-4"] == "anthropic/claude-sonnet-4"
                   && compModelLabels["openrouter/claude-sonnet-4"] == "openrouter/claude-sonnet-4"
                   && compModelLabels["openai/gpt-5"] == "gpt-5",
                   "comprehensive fixture disambiguates colliding claude-sonnet-4 models")

            let compProvs = sortedProviderEntries(comp)
            expect(compProvs.map(\.0) == ["anthropic", "openrouter", "nous", "local"],
                   "comprehensive fixture orders providers positive -> 0 -> nil, got \(compProvs.map(\.0))")

            let compTasks = sortedTaskEntries(comp)
            expect(compTasks.map(\.name) == ["code-review", "ordinary", "unknown"] && compTasks[0].partialTokens && hasNilWorkloadCost(comp),
                   "comprehensive fixture exercises partial tasks and nil workload cost")

            expect(comp.accounts?.count == 3, "comprehensive fixture decodes all 3 accounts (anthropic, openrouter, nous)")
            let orAcct = comp.accounts?.first { $0.provider == "openrouter" }
            expect(orAcct?.remainingUsd == 14.75 && orAcct?.currency == "USD",
                   "comprehensive fixture exercises OpenRouter USD credit account")
            let acctNow = Date(timeIntervalSince1970: 1_792_530_100)
            let orAcctAx = accountAccessibilityLabel(orAcct!, now: acctNow)
            expect(orAcctAx.contains("OpenRouter") && orAcctAx.contains("$14.75 remaining credit"),
                   "OpenRouter USD account AX label renders credit, got '\(orAcctAx)'")

            let compReceipt = formatUsageReceipt(comp, loadState: .success, launchScope: .appDefaultRoot)
            expect(compReceipt.contains("Total reasoning: 54,500 tokens (aggregate)")
                   && compReceipt.contains("Cache: 1,440,000 cache-read tokens")
                   && compReceipt.contains("Subscription tokens: 1,800,000 tokens")
                   && compReceipt.contains("Activity: 14 active days"),
                   "comprehensive fixture receipt includes reasoning, cache, subscription, and activity")
        }

        print("AutoUpdater UI: updateBannerPresentation across all states, dismissal, skip, and manual feedback")
        do {
            let release140 = UpdateRelease(
                version: SemVer(1, 4, 0),
                tagName: "v1.4.0",
                title: "v1.4.0",
                releaseNotes: "Daily auto-update",
                releasePageURL: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.4.0")!,
                downloadURL: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip")!
            )
            let checkedAt = Date(timeIntervalSince1970: 1_792_530_000)

            // Version tag formatting helper
            expect(formatUpdateVersionTag("1.3.1") == "v1.3.1", "formatUpdateVersionTag prefixes bare semver")
            expect(formatUpdateVersionTag("v1.3.1") == "v1.3.1", "formatUpdateVersionTag keeps lowercase v")
            expect(formatUpdateVersionTag("V1.3.1") == "v1.3.1", "formatUpdateVersionTag normalizes uppercase V")
            expect(formatUpdateVersionTag("version unavailable") == nil, "formatUpdateVersionTag rejects placeholder")
            expect(formatUpdateVersionTag("   ") == nil, "formatUpdateVersionTag rejects blank")

            // .idle -> always nil
            expect(updateBannerPresentation(state: .idle, currentVersionDisplay: "1.3.1") == nil,
                   ".idle returns nil")
            expect(updateBannerPresentation(state: .idle, currentVersionDisplay: "1.3.1", showManualCheckFeedback: true) == nil,
                   ".idle stays nil even with manualCheckFeedback")

            // .checking -> silent on background, visible on manual
            expect(updateBannerPresentation(state: .checking, currentVersionDisplay: "1.3.1") == nil,
                   "background .checking hides banner")
            let manualChecking = updateBannerPresentation(
                state: .checking, currentVersionDisplay: "1.3.1", showManualCheckFeedback: true
            )
            expect(manualChecking?.kind == .checking
                   && manualChecking?.title == "Checking for updates…"
                   && manualChecking?.showProgress == true
                   && manualChecking?.isPrimaryActionDisabled == true,
                   "manual .checking shows inline progress banner")

            // .upToDate -> silent on background, dismissible feedback on manual
            expect(updateBannerPresentation(state: .upToDate(checkedAt: checkedAt, latestVersion: SemVer(1, 3, 1)),
                                            currentVersionDisplay: "1.3.1") == nil,
                   "background .upToDate hides banner")
            let manualUpToDate = updateBannerPresentation(
                state: .upToDate(checkedAt: checkedAt, latestVersion: SemVer(1, 3, 1)),
                currentVersionDisplay: "1.3.1",
                showManualCheckFeedback: true
            )
            expect(manualUpToDate?.kind == .upToDate
                   && manualUpToDate?.title == "You're up to date"
                   && manualUpToDate?.detail == "Hermes Usage v1.3.1 is up to date."
                   && manualUpToDate?.showDismiss == true
                   && manualUpToDate?.showProgress == false,
                   "manual .upToDate shows dismissible confirmation with current version")

            let manualUpToDateUnavail = updateBannerPresentation(
                state: .upToDate(checkedAt: checkedAt, latestVersion: nil),
                currentVersionDisplay: "version unavailable",
                showManualCheckFeedback: true
            )
            expect(manualUpToDateUnavail?.detail == "No newer release is available.",
                   "manual .upToDate avoids fabricating version when unavailable")

            // .available -> visible, dismissed for session, skipped version
            let avail = updateBannerPresentation(
                state: .available(release140),
                currentVersionDisplay: "1.3.1"
            )
            expect(avail?.kind == .available
                   && avail?.title == "Update available: v1.4.0"
                   && avail?.detail == "v1.3.1 → v1.4.0"
                   && avail?.primaryActionTitle == "Install & Restart"
                   && avail?.showReleaseNotes == true
                   && avail?.showLater == true
                   && avail?.showSkip == true
                   && avail?.showProgress == false
                   && avail?.isPrimaryActionDisabled == false,
                   ".available exposes version delta and all actions")
            expect(avail?.accessibilityLabel == "Update available: v1.4.0, v1.3.1 → v1.4.0",
                   ".available AX label includes version delta")

            expect(updateBannerPresentation(state: .available(release140),
                                            currentVersionDisplay: "1.3.1",
                                            dismissedForSessionVersion: SemVer(1, 4, 0)) == nil,
                   ".available hidden when dismissed for session for matching version")
            expect(updateBannerPresentation(state: .available(release140),
                                            currentVersionDisplay: "1.3.1",
                                            dismissedForSessionVersion: SemVer(1, 3, 9)) != nil,
                   ".available stays visible when older version was dismissed")
            expect(updateBannerPresentation(state: .available(release140),
                                            currentVersionDisplay: "1.3.1",
                                            skippedVersion: SemVer(1, 4, 0)) == nil,
                   ".available hidden when matching version is skipped")
            expect(updateBannerPresentation(state: .available(release140),
                                            currentVersionDisplay: "1.3.1",
                                            skippedVersion: SemVer(1, 3, 9)) != nil,
                   ".available stays visible when an older version was skipped")

            // .downloading / .verifying / .installing
            let dl = updateBannerPresentation(state: .downloading(release140), currentVersionDisplay: "1.3.1")
            expect(dl?.kind == .inProgress
                   && dl?.title == "Downloading v1.4.0…"
                   && dl?.showProgress == true
                   && dl?.isPrimaryActionDisabled == true
                   && dl?.showLater == false && dl?.showSkip == false,
                   ".downloading shows inline progress and disables duplicate actions")

            let ver = updateBannerPresentation(state: .verifying(release140), currentVersionDisplay: "1.3.1")
            expect(ver?.kind == .inProgress
                   && ver?.title == "Verifying signature…"
                   && ver?.detail == "v1.4.0"
                   && ver?.showProgress == true
                   && ver?.isPrimaryActionDisabled == true,
                   ".verifying shows signature verification status")

            let inst = updateBannerPresentation(state: .installing(release140), currentVersionDisplay: "1.3.1")
            expect(inst?.kind == .inProgress
                   && inst?.title == "Installing & restarting…"
                   && inst?.detail == "v1.4.0"
                   && inst?.showProgress == true
                   && inst?.isPrimaryActionDisabled == true,
                   ".installing shows install & restart status")

            // .failed (with release, without release, dismissed)
            let failWithRel = updateBannerPresentation(
                state: .failed(message: "Signature verification failed.", release: release140),
                currentVersionDisplay: "1.3.1"
            )
            expect(failWithRel?.kind == .failed
                   && failWithRel?.title == "Update v1.4.0 failed"
                   && failWithRel?.detail == "Signature verification failed."
                   && failWithRel?.primaryActionTitle == "Retry"
                   && failWithRel?.showReleaseNotes == true
                   && failWithRel?.showDismiss == true,
                   ".failed with release shows error, Retry, Open Release Page, and Dismiss")

            let failCheck = updateBannerPresentation(
                state: .failed(message: "GitHub API rate limit exceeded.", release: nil),
                currentVersionDisplay: "1.3.1"
            )
            expect(failCheck?.kind == .failed
                   && failCheck?.title == "Update check failed"
                   && failCheck?.detail == "GitHub API rate limit exceeded."
                   && failCheck?.primaryActionTitle == "Retry"
                   && failCheck?.showReleaseNotes == true
                   && failCheck?.showDismiss == true,
                   ".failed without release titles as Update check failed")

            let failBlank = updateBannerPresentation(
                state: .failed(message: "   ", release: nil),
                currentVersionDisplay: "1.3.1"
            )
            expect(failBlank?.detail == "An unexpected error occurred.",
                   ".failed falls back to non-empty detail when message is blank")

            expect(updateBannerPresentation(state: .failed(message: "err", release: release140),
                                            currentVersionDisplay: "1.3.1",
                                            isFailureDismissed: true) == nil,
                   ".failed hidden when isFailureDismissed is true")
            expect(updateBannerPresentation(state: .failed(message: "err", release: release140),
                                            currentVersionDisplay: "1.3.1",
                                            dismissedForSessionVersion: SemVer(1, 4, 0)) == nil,
                   ".failed hidden when release version dismissed for session")
        }

        print("AutoUpdater UI: updateMenuItemTitle and aboutUpdatePresentation across all states")
        do {
            let release140 = UpdateRelease(
                version: SemVer(1, 4, 0),
                tagName: "v1.4.0",
                title: "v1.4.0",
                releasePageURL: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.4.0")!,
                downloadURL: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip")!
            )
            let checkedAt = Date(timeIntervalSince1970: 1_792_530_000)

            expect(updateMenuItemTitle(state: .idle) == "Check for Updates…", "menu title for .idle")
            expect(updateMenuItemTitle(state: .checking) == "Checking for Updates…", "menu title for .checking")
            expect(updateMenuItemTitle(state: .upToDate(checkedAt: checkedAt, latestVersion: SemVer(1, 3, 1))) == "Check for Updates…",
                   "menu title for .upToDate")
            expect(updateMenuItemTitle(state: .available(release140)) == "Install Update v1.4.0…",
                   "menu title for .available")
            expect(shouldInstallFromUpdateMenu(state: .available(release140)),
                   "unskipped .available installs from More menu")
            expect(updateMenuItemTitle(state: .available(release140), skippedVersion: SemVer(1, 4, 0)) == "Check for Updates…",
                   "skipped .available restores 'Check for Updates…' in More menu")
            expect(!shouldInstallFromUpdateMenu(state: .available(release140), skippedVersion: SemVer(1, 4, 0)),
                   "skipped .available routes More menu click to manual checkNow instead of install")
            expect(updateMenuItemTitle(state: .available(release140), skippedVersion: SemVer(1, 3, 9)) == "Install Update v1.4.0…",
                   "older skipped version does not suppress newer .available in More menu")
            expect(shouldInstallFromUpdateMenu(state: .available(release140), skippedVersion: SemVer(1, 3, 9)),
                   "older skipped version keeps install action for newer .available")
            expect(updateMenuItemTitle(state: .downloading(release140)) == "Downloading v1.4.0…",
                   "menu title for .downloading")
            expect(updateMenuItemTitle(state: .verifying(release140)) == "Verifying v1.4.0…",
                   "menu title for .verifying")
            expect(updateMenuItemTitle(state: .installing(release140)) == "Installing v1.4.0…",
                   "menu title for .installing")
            expect(updateMenuItemTitle(state: .failed(message: "err", release: release140)) == "Check for Updates…",
                   "menu title for .failed")

            let aboutIdleRelease = aboutUpdatePresentation(state: .idle, currentVersionDisplay: "1.3.1", isAutomaticCheckEnabled: true)
            expect(aboutIdleRelease.actionTitle == "Check for Updates…"
                   && !aboutIdleRelease.isActionDisabled
                   && !aboutIdleRelease.isInstallAction
                   && aboutIdleRelease.statusText.contains("once a day"),
                   "About panel .idle for release build mentions daily checks")

            let aboutIdleDev = aboutUpdatePresentation(state: .idle, currentVersionDisplay: "0.0.0", isAutomaticCheckEnabled: false)
            expect(aboutIdleDev.actionTitle == "Check for Updates…"
                   && aboutIdleDev.statusText.contains("untagged"),
                   "About panel .idle for dev build notes automatic checks paused")

            let aboutChecking = aboutUpdatePresentation(state: .checking, currentVersionDisplay: "1.3.1")
            expect(aboutChecking.isActionDisabled && aboutChecking.statusText == "Checking for updates…",
                   "About panel .checking disables duplicate click")

            let aboutUpToDate = aboutUpdatePresentation(state: .upToDate(checkedAt: checkedAt, latestVersion: SemVer(1, 3, 1)),
                                                        currentVersionDisplay: "1.3.1")
            expect(aboutUpToDate.statusText == "Up to date (v1.3.1)" && aboutUpToDate.actionTitle == "Check for Updates…",
                   "About panel .upToDate shows current version")

            let aboutAvail = aboutUpdatePresentation(state: .available(release140), currentVersionDisplay: "1.3.1")
            expect(aboutAvail.actionTitle == "Install v1.4.0 & Restart"
                   && aboutAvail.isInstallAction
                   && !aboutAvail.isActionDisabled
                   && aboutAvail.showOpenReleasePage,
                   "About panel .available offers Install vX.Y.Z & Restart and Release Notes")

            let aboutSkipped = aboutUpdatePresentation(
                state: .available(release140),
                currentVersionDisplay: "1.3.1",
                isAutomaticCheckEnabled: true,
                skippedVersion: SemVer(1, 4, 0)
            )
            expect(aboutSkipped.actionTitle == "Check for Updates…"
                   && !aboutSkipped.isInstallAction
                   && !aboutSkipped.isActionDisabled
                   && !aboutSkipped.showOpenReleasePage
                   && aboutSkipped.statusText == "Skipped v1.4.0 · Checks automatically for newer releases.",
                   "About panel skipped .available exposes Check for Updates… to re-check/clear skip, got '\(aboutSkipped.statusText)'")

            let aboutOlderSkipped = aboutUpdatePresentation(
                state: .available(release140),
                currentVersionDisplay: "1.3.1",
                isAutomaticCheckEnabled: true,
                skippedVersion: SemVer(1, 3, 9)
            )
            expect(aboutOlderSkipped.isInstallAction && aboutOlderSkipped.actionTitle == "Install v1.4.0 & Restart",
                   "About panel ignores older skipped version when newer release is available")

            // menuBarAvailableUpdateVersion gating (respects Skip, Later, and non-.available states)
            expect(menuBarAvailableUpdateVersion(state: .available(release140), isUpdateBannerVisible: true) == SemVer(1, 4, 0),
                   "menuBarAvailableUpdateVersion returns version when .available and banner visible")
            expect(menuBarAvailableUpdateVersion(state: .available(release140), isUpdateBannerVisible: false) == nil,
                   "menuBarAvailableUpdateVersion returns nil when skipped or dismissed for session")
            expect(menuBarAvailableUpdateVersion(state: .downloading(release140), isUpdateBannerVisible: true) == nil,
                   "menuBarAvailableUpdateVersion returns nil while downloading")
            expect(menuBarAvailableUpdateVersion(state: .installing(release140), isUpdateBannerVisible: true) == nil,
                   "menuBarAvailableUpdateVersion returns nil while installing")
            expect(menuBarAvailableUpdateVersion(state: .failed(message: "err", release: release140), isUpdateBannerVisible: true) == nil,
                   "menuBarAvailableUpdateVersion returns nil when failed")

            let aboutDl = aboutUpdatePresentation(state: .downloading(release140), currentVersionDisplay: "1.3.1")
            let aboutVer = aboutUpdatePresentation(state: .verifying(release140), currentVersionDisplay: "1.3.1")
            let aboutInst = aboutUpdatePresentation(state: .installing(release140), currentVersionDisplay: "1.3.1")
            expect(aboutDl.isActionDisabled && aboutVer.isActionDisabled && aboutInst.isActionDisabled,
                   "About panel disables action button during download/verify/install")

            let aboutFailWithRel = aboutUpdatePresentation(state: .failed(message: "Read-only volume", release: release140),
                                                           currentVersionDisplay: "1.3.1")
            expect(aboutFailWithRel.isInstallAction
                   && aboutFailWithRel.showOpenReleasePage
                   && aboutFailWithRel.statusText.contains("Read-only volume"),
                   "About panel .failed with release exposes error and install/release page recovery")

            let aboutFailCheck = aboutUpdatePresentation(state: .failed(message: "Offline", release: nil),
                                                         currentVersionDisplay: "1.3.1")
            expect(!aboutFailCheck.isInstallAction
                   && aboutFailCheck.actionTitle == "Check for Updates…"
                   && aboutFailCheck.showOpenReleasePage,
                   "About panel .failed without release offers re-check and release page")
        }

        print("AutoUpdater UI: menuBarPresentation with availableUpdateVersion never misuses warning icon")
        do {
            let now = Date()
            let healthyRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":1234}"
            ))
            let noUpdate = menuBarPresentation(
                record: healthyRec, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: now, updatedAt: now, launchScope: .appDefaultRoot, now: now
            )
            expect(noUpdate.symbolName == "chart.bar.fill"
                   && !noUpdate.help.contains("Update v")
                   && !noUpdate.accessibilityLabel.contains("Update v"),
                   "default availableUpdateVersion=nil leaves menuBarPresentation unchanged")

            let withUpdate = menuBarPresentation(
                record: healthyRec, loadState: .success, isStale: false, isDayStale: false,
                accountingDate: now, updatedAt: now, launchScope: .appDefaultRoot,
                availableUpdateVersion: SemVer(1, 4, 0), now: now
            )
            expect(withUpdate.symbolName == "chart.bar.fill",
                   "availableUpdateVersion MUST NOT switch icon to exclamationmark.triangle.fill, got '\(withUpdate.symbolName)'")
            expect(withUpdate.statusText == "1.2k",
                   "availableUpdateVersion preserves compact token statusText")
            expect(withUpdate.help.contains("Update v1.4.0 available"),
                   "availableUpdateVersion appended to help, got '\(withUpdate.help)'")
            expect(withUpdate.accessibilityLabel.contains("Update v1.4.0 available"),
                   "availableUpdateVersion appended to accessibilityLabel, got '\(withUpdate.accessibilityLabel)'")

            let staleWithUpdate = menuBarPresentation(
                record: healthyRec, loadState: .stale("timeout"), isStale: true, isDayStale: false,
                accountingDate: now, updatedAt: now, launchScope: .appDefaultRoot,
                availableUpdateVersion: SemVer(1, 4, 0), now: now
            )
            expect(staleWithUpdate.symbolName == "exclamationmark.triangle.fill",
                   "stale warning still keeps exclamationmark.triangle.fill when update is also available")
            expect(staleWithUpdate.help.contains("Warning:") && staleWithUpdate.help.contains("Update v1.4.0 available"),
                   "stale help retains warning and appends update notice")
            expect(staleWithUpdate.accessibilityLabel.contains("warning:") && staleWithUpdate.accessibilityLabel.contains("Update v1.4.0 available"),
                   "stale AX retains warning and appends update notice")
        }

        print("AutoUpdater UI: AppVersion + AutoUpdater compatibility (AboutVersionTests parity)")
        do {
            let releaseVer = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "1.3.1",
                "CFBundleVersion": "88",
                "HermesUsageReleaseChannel": "release",
            ])
            let devVer = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "0.0.0",
                "CFBundleVersion": "88",
            ])
            let missingVer = AppVersion(infoDictionary: nil)

            expect(releaseVer.shortVersionDisplay == "1.3.1" && releaseVer.buildDisplay == "88" && releaseVer.statusDisplay == "Release",
                   "AppVersion release fields preserved")
            expect(devVer.shortVersionDisplay == "0.0.0" && devVer.statusDisplay == "Development build (untagged)",
                   "AppVersion dev fields preserved")
            expect(missingVer.shortVersionDisplay == "version unavailable" && missingVer.statusDisplay == "version unavailable",
                   "AppVersion unavailable fields preserved")

            let suiteName = "com.hermes.usage.i2tests.\(UUID().uuidString)"
            let ephemeralDefaults = UserDefaults(suiteName: suiteName)!
            defer { ephemeralDefaults.removePersistentDomain(forName: suiteName) }

            let (relAutoEnabled, devAutoEnabled, missingAutoEnabled) = await MainActor.run { () -> (Bool, Bool, Bool) in
                let relUpdater = AutoUpdater(
                    currentVersionString: releaseVer.shortVersion ?? "",
                    isReleaseChannel: releaseVer.isPublishedRelease,
                    userDefaults: ephemeralDefaults
                )
                let devUpdater = AutoUpdater(
                    currentVersionString: devVer.shortVersion ?? "",
                    isReleaseChannel: devVer.isPublishedRelease,
                    userDefaults: ephemeralDefaults
                )
                let missingUpdater = AutoUpdater(
                    currentVersionString: missingVer.shortVersion ?? "",
                    isReleaseChannel: missingVer.isPublishedRelease,
                    userDefaults: ephemeralDefaults
                )
                return (relUpdater.isAutomaticCheckEnabled, devUpdater.isAutomaticCheckEnabled, missingUpdater.isAutomaticCheckEnabled)
            }
            expect(relAutoEnabled, "release AppVersion enables daily automatic update checks")
            expect(!devAutoEnabled, "0.0.0 dev AppVersion disables automatic update checks")
            expect(!missingAutoEnabled, "unreadable AppVersion disables automatic update checks")
        }

        // ---- Audit regressions (#8.1–#8.14, #11.3.1–#11.3.3) ----

        print("Audit #8.1: mainContentRoute shares one structural branch across .loading/.success/.stale")
        do {
            let popRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":42}"
            ))
            let snap = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: 1000, expiresAt: 1600, source: "test", plan: "Pro", windows: [],
                available: true, status: "observed", accessStatus: "allowed", remainingUsd: 5.0, currency: "USD"
            )
            expect(mainContentRoute(loadState: .initial, record: nil, accounts: []) == .loadingPlaceholder,
                   ".initial routes to loadingPlaceholder")
            expect(mainContentRoute(loadState: .loading, record: nil, accounts: []) == .loadingPlaceholder,
                   "empty .loading routes to loadingPlaceholder")
            expect(mainContentRoute(loadState: .loading, record: popRec, accounts: []) == .populated,
                   ".loading with retained record routes to .populated")
            expect(mainContentRoute(loadState: .loading, record: nil, accounts: [snap]) == .populated,
                   ".loading with retained accounts routes to .populated")
            expect(mainContentRoute(loadState: .success, record: popRec, accounts: []) == .populated,
                   ".success routes to identical .populated branch")
            expect(mainContentRoute(loadState: .stale("err"), record: popRec, accounts: []) == .populated,
                   ".stale routes to identical .populated branch")
        }

        print("Audit #8.2: shouldRefreshForStaleAccounts gates expired storms while allowing newly crossed boundaries")
        do {
            let t0 = Date(timeIntervalSince1970: 1_750_000_000)
            let alreadyExpired = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: t0.timeIntervalSince1970 - 700, expiresAt: t0.timeIntervalSince1970 - 10,
                source: "test", plan: "Pro", windows: [], available: true, status: "observed",
                accessStatus: "allowed", remainingUsd: 5.0, currency: "USD"
            )
            expect(!shouldRefreshForStaleAccounts(accounts: [alreadyExpired], lastRefreshAt: t0, now: t0.addingTimeInterval(5)),
                   "already-expired snapshot within 60s cooldown does NOT re-trigger refresh")
            expect(shouldRefreshForStaleAccounts(accounts: [alreadyExpired], lastRefreshAt: t0, now: t0.addingTimeInterval(60)),
                   "already-expired snapshot re-triggers once 60s cooldown elapses")

            let crossingSoon = AccountSnapshot(
                schemaVersion: 1, provider: "anthropic", scope: "account", accountSelection: "auto",
                fetchedAt: t0.timeIntervalSince1970 - 590, expiresAt: t0.timeIntervalSince1970 + 10,
                source: "test", plan: "Max",
                windows: [AccountWindow(label: "5h", usedPercent: 50, remainingPercent: 50, resetAt: t0.timeIntervalSince1970 + 5)],
                available: true, status: "observed", accessStatus: "allowed", remainingUsd: nil, currency: nil
            )
            expect(!shouldRefreshForStaleAccounts(accounts: [crossingSoon], lastRefreshAt: t0, now: t0.addingTimeInterval(3)),
                   "fresh snapshot before resetAt does not trigger")
            expect(shouldRefreshForStaleAccounts(accounts: [crossingSoon], lastRefreshAt: t0, now: t0.addingTimeInterval(6)),
                   "newly crossed resetAt after lastRefreshAt triggers immediately once")
            expect(!shouldRefreshForStaleAccounts(accounts: [crossingSoon], lastRefreshAt: t0.addingTimeInterval(7), now: t0.addingTimeInterval(9)),
                   "after refreshing past resetAt, repeat opens before expiry stay quiet")
            expect(shouldRefreshForStaleAccounts(accounts: [crossingSoon], lastRefreshAt: t0.addingTimeInterval(7), now: t0.addingTimeInterval(11)),
                   "newly crossed expiresAt after prior refresh triggers immediately once")
        }

        print("Audit #8.3 + #8.14: UsageModel weak-self deallocation and uncaughtSignal classification")
        do {
            let sigOut = CollectorRunner.classify(
                exitStatus: 9,
                terminationReason: .uncaughtSignal,
                timedOut: false,
                outputTruncated: false,
                data: Data(),
                stderrText: "",
                elapsed: 0.1
            )
            if case .failure(let msg) = sigOut.kind {
                expect(msg.contains("signal 9") && !msg.contains("exit 9"),
                       "uncaughtSignal classified as signal 9, got '\(msg)'")
            } else {
                expect(false, "expected failure for uncaughtSignal")
            }

            // Verify UsageModel does not strongly retain itself in its refresh Task while blocked.
            let gated = GatedExecutor([
                CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":1}"
                )), elapsed: 0.01)
            ], blockOnCall: 1)
            weak var weakModel: UsageModel?
            var strongModel: UsageModel? = await MainActor.run { UsageModel(executor: gated, collectorTimeout: 5) }
            weakModel = strongModel
            let entered = await gated.waitForBlockedCall(timeoutSeconds: 2)
            expect(entered, "dealloc probe entered blocked executor")
            await MainActor.run { strongModel = nil }
            expect(weakModel == nil, "UsageModel deallocates promptly without strong self retain in refresh task")
            gated.releaseBlockedCall.signal()
        }

        print("Audit #8.6: WeekBars stores todayString for midnight diffing")
        do {
            let days = [
                RecentDay(date: "2026-10-19", messageCount: 100),
                RecentDay(date: "2026-10-20", messageCount: 200),
            ]
            let beforeMidnight = WeekBars(days: days, palettePrimary: .primary, paletteSecondary: .secondary, todayString: "2026-10-20")
            let afterMidnight = WeekBars(days: days, palettePrimary: .primary, paletteSecondary: .secondary, todayString: "2026-10-21")
            expect(beforeMidnight.todayString == "2026-10-20" && afterMidnight.todayString == "2026-10-21"
                   && beforeMidnight.todayString != afterMidnight.todayString,
                   "WeekBars carries todayString as a distinct stored property across midnight")
        }

        print("Audit #8.8: ManualUpdateCheckBannerState resets on close and background checks")
        do {
            var state = ManualUpdateCheckBannerState.inactive
            expect(!state.showsFeedback, "inactive suppresses background check banners")
            state.handleUpdaterStateChange(.checking)
            expect(!state.showsFeedback, "silent background .checking stays hidden")
            state.handleUpdaterStateChange(.upToDate(checkedAt: Date(), latestVersion: nil))
            expect(!state.showsFeedback, "silent background .upToDate stays hidden")

            state.beginManualCheck()
            expect(state.showsFeedback, "manual check enables feedback")
            state.handleUpdaterStateChange(.checking)
            expect(state.showsFeedback, "manual .checking stays visible")
            state.handleUpdaterStateChange(.upToDate(checkedAt: Date(), latestVersion: nil))
            expect(state == .showingUpToDate && state.showsFeedback, "manual .upToDate stays visible until dismissed or closed")

            // A later background check starting after .upToDate must suppress feedback
            state.handleUpdaterStateChange(.checking)
            expect(state == .inactive && !state.showsFeedback,
                   "subsequent background .checking after manual .upToDate resets feedback state")

            // Closing the popover (onDisappear -> reset()) clears feedback
            state.beginManualCheck()
            state.handleUpdaterStateChange(.upToDate(checkedAt: Date(), latestVersion: nil))
            state.reset()
            expect(state == .inactive && !state.showsFeedback, "reset() on popover close clears manual check state")
        }

        print("Audit #8.9 + #11.3.3: per-provider expired retention, row ordering, and quota-only noStores")
        do {
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let expAnthropic = AccountSnapshot(
                schemaVersion: 1, provider: "anthropic", scope: "account", accountSelection: "auto",
                fetchedAt: now.timeIntervalSince1970 - 700, expiresAt: now.timeIntervalSince1970 - 10,
                source: "claude-code", plan: "Max", windows: [], available: true,
                status: "observed", accessStatus: "unknown", remainingUsd: nil, currency: nil
            )
            let freshOpenRouter = AccountSnapshot(
                schemaVersion: 1, provider: "openrouter", scope: "account", accountSelection: "auto",
                fetchedAt: now.timeIntervalSince1970 - 10, expiresAt: now.timeIntervalSince1970 + 590,
                source: "openrouter", plan: "Pay-as-you-go", windows: [], available: true,
                status: "observed", accessStatus: "unknown", remainingUsd: 12.0, currency: "USD"
            )
            let freshNous = AccountSnapshot(
                schemaVersion: 1, provider: "nous", scope: "account", accountSelection: "auto",
                fetchedAt: now.timeIntervalSince1970 - 10, expiresAt: now.timeIntervalSince1970 + 590,
                source: "hermes-account-usage", plan: "Pro", windows: [], available: true,
                status: "observed", accessStatus: "allowed", remainingUsd: 4.0, currency: "USD"
            )

            // 1 of 2 providers expired on disk -> collector returns only fresh openrouter -> expired anthropic retained!
            let partialRetained = mergeRetainedAccounts(
                previous: [expAnthropic, freshOpenRouter],
                previousScope: .appDefaultRoot,
                incoming: [freshOpenRouter],
                incomingScope: .appDefaultRoot,
                now: now
            )
            expect(partialRetained.map(\.provider) == ["openrouter", "anthropic"],
                   "#11.3.3: expired anthropic retained per-provider alongside fresh openrouter, got \(partialRetained.map(\.provider))")

            // Unexpired nous removed on disk while openrouter stays -> nous NOT retained
            let deletedFresh = mergeRetainedAccounts(
                previous: [freshNous, freshOpenRouter],
                previousScope: .appDefaultRoot,
                incoming: [freshOpenRouter],
                incomingScope: .appDefaultRoot,
                now: now
            )
            expect(deletedFresh.map(\.provider) == ["openrouter"],
                   "deleted fresh provider is cleared rather than retained, got \(deletedFresh.map(\.provider))")

            // orderedAccountSnapshots puts fresh rows first and retains total count == rendered count
            let ordered = orderedAccountSnapshots([expAnthropic, freshOpenRouter], now: now)
            expect(ordered.count == 2 && ordered.map(\.provider) == ["openrouter", "anthropic"],
                   "#8.9: orderedAccountSnapshots places fresh first and preserves total row count")

            // Quota-only setup (hasLocalStats: false) followed by noStores when all snapshots expire
            // transitions to .noStores (not .stale) while keeping expired accounts retained.
            let liveNow = Int(Date().timeIntervalSince1970)
            let quotaOnlyJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\",\"accountSelection\":\"auto\"," +
                "\"fetchedAt\":\(liveNow - 700),\"expiresAt\":\(liveNow - 10),\"source\":\"test\",\"plan\":\"Pro\"," +
                "\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\",\"remainingUsd\":5.0,\"currency\":\"USD\"}]}"
            let mQuotaOnly = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([
                    CollectorOutcome(kind: .success(jsonData(quotaOnlyJSON)), elapsed: 0.01),
                    CollectorOutcome(kind: .noStores("no Hermes Agent session store found"), elapsed: 0.01),
                ])
                return UsageModel(executor: ex, collectorTimeout: 5, launchScope: .appDefaultRoot)
            }
            _ = await drainModel(mQuotaOnly)
            expect(mQuotaOnly.loadState == .noData && mQuotaOnly.effectiveAccounts.count == 1,
                   "quota-only initial load sets .noData with 1 account")
            await MainActor.run { mQuotaOnly.refresh() }
            _ = await drainModel(mQuotaOnly)
            if case .noStores = mQuotaOnly.loadState {
                expect(!mQuotaOnly.isStale && mQuotaOnly.effectiveAccounts.count == 1,
                       "#11.3.3: quota-only .noData → .noStores does not fabricate .stale and retains expired account")
            } else {
                expect(false, "expected .noStores for quota-only expiry, got \(mQuotaOnly.loadState)")
            }
        }

        print("Audit #8.10: raw accountingDate string survives westward timezone travel")
        do {
            let utcMinus4 = TimeZone(secondsFromGMT: -4 * 3600)!
            let utcMinus7 = TimeZone(secondsFromGMT: -7 * 3600)!
            let utcPlus9 = TimeZone(secondsFromGMT: 9 * 3600)!
            // 2026-10-20 18:00:00Z -> 14:00 in UTC-4 (Oct 20), 11:00 in UTC-7 (Oct 20), 03:00 in UTC+9 (Oct 21)
            let instant = ISO8601DateFormatter().date(from: "2026-10-20T18:00:00Z")!
            expect(!isCalendarDayStale(accountingDateString: "2026-10-20", updatedAt: instant, now: instant, timeZone: utcMinus4),
                   "same day in UTC-4 is not stale")
            expect(!isCalendarDayStale(accountingDateString: "2026-10-20", updatedAt: instant, now: instant, timeZone: utcMinus7),
                   "#8.10: westward travel UTC-4 → UTC-7 on same calendar day is NOT falsely stale")
            expect(isCalendarDayStale(accountingDateString: "2026-10-20", updatedAt: instant, now: instant, timeZone: utcPlus9),
                   "#8.10: eastward travel across midnight into Oct 21 IS day-stale")

            let badDateRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"accountingDate\":\"2026-02-30\"}"
            ))
            expect(recordAccountingDateString(badDateRec) == nil, "invalid calendar date string rejected cleanly")
        }

        print("Audit #11.3.1: actual-cost-only and subscription-included providers are not unknown cost")
        do {
            let actualAndSubRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{" +
                "\"anthropic\":{\"tokens\":1000,\"estimatedCostUsd\":1.50,\"actualCostUsd\":null}," +
                "\"openrouter\":{\"tokens\":2000,\"estimatedCostUsd\":null,\"actualCostUsd\":2.35}," +
                "\"openai-codex\":{\"tokens\":3000,\"subscriptionTokens\":3000,\"estimatedCostUsd\":null,\"actualCostUsd\":null}" +
                "}," +
                "\"details\":{\"providerKeySpace\":\"canonical\"," +
                "\"totals\":{\"estimatedUsd\":1.50,\"actualUsd\":2.35,\"latestStatusRows\":{\"estimated\":1,\"actual\":2,\"included\":3,\"unknown\":0}}," +
                "\"providers\":{" +
                "\"anthropic\":{\"estimatedUsd\":1.50,\"actualUsd\":null,\"latestStatusRows\":{\"estimated\":1,\"actual\":0,\"included\":0,\"unknown\":0}}," +
                "\"openrouter\":{\"estimatedUsd\":null,\"actualUsd\":2.35,\"latestStatusRows\":{\"estimated\":0,\"actual\":2,\"included\":0,\"unknown\":0}}," +
                "\"openai-codex\":{\"estimatedUsd\":null,\"actualUsd\":null,\"latestStatusRows\":{\"estimated\":0,\"actual\":0,\"included\":3,\"unknown\":0}}" +
                "}}}"
            ))
            expect(!hasNilProviderCost(actualAndSubRec),
                   "#11.3.1: actual-only + subscription-included providers do not trigger hasNilProviderCost")
            expect(!hasUnknownCostContributor(actualAndSubRec),
                   "#11.3.1: hasUnknownCostContributor is false when all providers are estimated, actual, or subscription-included")
            expect(unknownCostContributorCount(actualAndSubRec) == 0,
                   "#11.3.1: unknownCostContributorCount is 0, got \(unknownCostContributorCount(actualAndSubRec))")
            expect(!shouldShowCostUnavailableLegend(actualAndSubRec),
                   "#11.3.1: no spurious '— Cost unavailable; not zero' legend when no unknown costs exist")
            expect(totalsCostChipText(actualAndSubRec) == "$1.50",
                   "#11.3.1: Est. USD chip stays unqualified '$1.50', got '\(totalsCostChipText(actualAndSubRec))'")

            // Mixed subscription-included + unknown row MUST still flag unknown cost
            let mixedSubUnknown = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{\"openai-codex\":{\"tokens\":3000,\"subscriptionTokens\":1000,\"estimatedCostUsd\":null,\"actualCostUsd\":null}}," +
                "\"details\":{\"providerKeySpace\":\"canonical\"," +
                "\"totals\":{\"estimatedUsd\":0.0,\"latestStatusRows\":{\"estimated\":0,\"actual\":0,\"included\":2,\"unknown\":1}}," +
                "\"providers\":{\"openai-codex\":{\"estimatedUsd\":null,\"actualUsd\":null,\"latestStatusRows\":{\"estimated\":0,\"actual\":0,\"included\":2,\"unknown\":1}}}}}"
            ))
            expect(hasNilProviderCost(mixedSubUnknown) && hasUnknownCostContributor(mixedSubUnknown),
                   "#11.3.1: subscription provider with unknown rows still flags unknown cost")
        }

        print("Audit #8.11–#8.14: safe resourceURL, idempotent start(), structured diagnostics, receipt fallback, calls compact/singular")
        do {
            // #8.11: missing Bundle.resourceURL returns failure cleanly without force-unwrap crash
            let missingExec = defaultCollectorExecutor(resourceURL: nil)
            let missingOut = missingExec.run(timeout: 5, maxOutputBytes: 1024, maxErrorBytes: 1024)
            if case .failure(let msg) = missingOut.kind {
                expect(msg.contains("missing app bundle resources"), "#8.11: missing resourceURL returns clean failure: \(msg)")
            } else {
                expect(false, "#8.11: expected failure for nil resourceURL")
            }

            // #8.12: calling start() twice does not leak or crash
            let exStart = ScriptedExecutor([
                CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":10}")), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData("{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"todayTotalTokens\":20}")), elapsed: 0.01),
            ])
            let mStart = await MainActor.run { UsageModel(executor: exStart, collectorTimeout: 5) }
            _ = await drainModel(mStart)
            await MainActor.run { mStart.start() }
            _ = await drainModel(mStart)
            expect(mStart.record?.todayTotalTokens == 20 && exStart.runCount == 2,
                   "#8.12: repeated start() invalidates prior timer and refreshes cleanly")

            // #8.13: structured diagnostics for .unreadable and .unrecognized
            let mDiagUnreadable = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                    "\"details\":{\"truncated\":true,\"warnings\":[\"store_unreadable\",\"sqlite_error\"],\"stores\":{\"found\":2,\"scanned\":0,\"failed\":2}}}"
                )), elapsed: 0.01)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(mDiagUnreadable)
            if case .unreadable(let diag) = mDiagUnreadable.loadState {
                expect(diag.contains("2 of 2 stores unreadable") && diag.contains("SQLite read error"),
                       "#8.13: .unreadable carries structured warning diagnostics, got '\(diag)'")
            } else {
                expect(false, "#8.13: expected .unreadable, got \(mDiagUnreadable.loadState)")
            }

            let mDiagUnrec = await MainActor.run { () -> UsageModel in
                let ex = ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(
                    "{\"id\":\"other\",\"name\":\"Hermes Agent\",\"schemaVersion\":2}"
                )), elapsed: 0.01)])
                return UsageModel(executor: ex, collectorTimeout: 5)
            }
            _ = await drainModel(mDiagUnrec)
            if case .unrecognized(let diag) = mDiagUnrec.loadState {
                expect(diag.contains("unexpected id 'other'") && diag.contains("unsupported schemaVersion 2") && diag.contains("hasLocalStats"),
                       "#8.13: .unrecognized carries failed contract fields, got '\(diag)'")
            } else {
                expect(false, "#8.13: expected .unrecognized, got \(mDiagUnrec.loadState)")
            }

            // #8.14: formatUsageReceipt aligns with totalsTokensDisplay when details.totals == nil
            let legacyExactRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{\"m1\":{\"inputTokens\":1000,\"outputTokens\":500,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0}}}"
            ))
            let legacyExactReceipt = formatUsageReceipt(legacyExactRec, loadState: .success, launchScope: .appDefaultRoot)
            expect(legacyExactReceipt.contains("Recorded history: 1,500 tokens"),
                   "#8.14: receipt falls back to modelUsage sum when details.totals == nil, got '\(legacyExactReceipt)'")

            let legacyPartialRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{\"m1\":{\"inputTokens\":1000,\"outputTokens\":null,\"cacheReadInputTokens\":null,\"cacheCreationInputTokens\":null}}}"
            ))
            let legacyPartialReceipt = formatUsageReceipt(legacyPartialRec, loadState: .success, launchScope: .appDefaultRoot)
            expect(legacyPartialReceipt.contains("Recorded history: at least 1,000 tokens"),
                   "#8.14: receipt qualifies partial modelUsage fallback when details.totals == nil, got '\(legacyPartialReceipt)'")

            // #8.14: totalsCallsDisplay compact formatting and singular/plural across helpers
            let oneCallRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"details\":{\"totals\":{\"calls\":1}}}"
            ))
            let bigCallsRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true,\"details\":{\"totals\":{\"calls\":125000}}}"
            ))
            expect(totalsCallsDisplay(oneCallRec).value == "1" && totalsCallsDisplay(oneCallRec).help == "1 reported call",
                   "#8.14: totalsCallsDisplay singular '1 reported call'")
            expect(totalsCallsDisplay(bigCallsRec).value == "125k" && totalsCallsDisplay(bigCallsRec).help == "125,000 reported calls",
                   "#8.14: totalsCallsDisplay formats >=100k compactly as '125k' with exact help")
            expect(formatCallAvailability(calls: 1, unknownCallRows: nil) == "1 reported call",
                   "#8.14: formatCallAvailability singular '1 reported call'")
            let oneCallTask = WorkloadEntry(name: "t", tokens: 100, partialTokens: false, calls: 1, unknownCallRows: 0, estimatedUsd: 0.01)
            expect(formatWorkloadAccessibilitySummary(oneCallTask).contains("1 call,")
                   && !formatWorkloadAccessibilitySummary(oneCallTask).contains("1 calls"),
                   "#8.14: formatWorkloadAccessibilitySummary singular '1 call'")
        }

        // ---- Real-Time Watcher, Coalescing, Quota Boundary & UI Accuracy Regression Tests ----

        print("Realtime: classifyHermesFileEventPaths routing (usage-export vs state.db/WAL/profiles vs unrelated)")
        do {
            let home = URL(fileURLWithPath: "/tmp/hermes-classify-test", isDirectory: true)
            expect(classifyHermesFileEventPaths(["/tmp/hermes-classify-test/usage-export/anthropic.json"], hermesHome: home) == .usageExportOnly,
                   "usage-export/*.json classifies as .usageExportOnly")
            expect(classifyHermesFileEventPaths(["/tmp/hermes-classify-test/usage-export"], hermesHome: home) == .usageExportOnly,
                   "usage-export directory classifies as .usageExportOnly")
            expect(classifyHermesFileEventPaths(["/tmp/hermes-classify-test/state.db-wal"], hermesHome: home) == .localStore,
                   "state.db-wal classifies as .localStore")
            expect(classifyHermesFileEventPaths(["/tmp/hermes-classify-test/state.db-shm"], hermesHome: home) == .localStore,
                   "state.db-shm classifies as .localStore")
            expect(classifyHermesFileEventPaths(["/tmp/hermes-classify-test/profiles/work/state.db-wal"], hermesHome: home) == .localStore,
                   "profiles/<name>/state.db-wal classifies as .localStore")
            expect(classifyHermesFileEventPaths(["/tmp/hermes-classify-test/profiles/newprof"], hermesHome: home) == .localStore,
                   "new profile directory classifies as .localStore")
            expect(classifyHermesFileEventPaths(["/tmp/hermes-classify-test"], hermesHome: home) == .localStore,
                   "root hermesHome event classifies as .localStore")
            expect(classifyHermesFileEventPaths([
                "/tmp/hermes-classify-test/usage-export/anthropic.json",
                "/tmp/hermes-classify-test/state.db-wal",
            ], hermesHome: home) == .localStore,
                   "mixed batch promotes to .localStore")
            expect(classifyHermesFileEventPaths([
                "/tmp/hermes-classify-test/config.yaml",
                "/tmp/hermes-classify-test/.DS_Store",
                "/tmp/hermes-classify-test/profiles/work/debug.log",
            ], hermesHome: home) == nil,
                   "unrelated files under hermesHome are ignored (nil)")

            // Symlink-resolved /private/tmp matches /tmp root
            expect(classifyHermesFileEventPaths(["/private/tmp/hermes-classify-test/usage-export/nous.json"], hermesHome: home) == .usageExportOnly,
                   "real /private/tmp event matches /tmp hermesHome root")

            // effectiveHermesHome respects HERMES_HOME override and default ~/.hermes
            expect(effectiveHermesHome(environment: ["HERMES_HOME": "/custom/hermes"]).path == "/custom/hermes",
                   "effectiveHermesHome honors HERMES_HOME")
            expect(effectiveHermesHome(environment: [:]).path.hasSuffix("/.hermes"),
                   "effectiveHermesHome defaults to ~/.hermes")
        }

        print("Realtime: watcher debouncing, --limits-only merge, pendingRefresh coalescing, fallback timer reset, and teardown")
        do {
            let now = Date()
            let nowEpoch = Int(now.timeIntervalSince1970)
            let isoNow = ISO8601DateFormatter().string(from: now)
            let todayStr = calendarDayString(from: now)

            let initialFullJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(isoNow)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":1234," +
                "\"accounts\":[]}"
            let limitsOnlyJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                "\"updatedAt\":\"\(isoNow)\",\"accounts\":[{\"schemaVersion\":1,\"provider\":\"anthropic\",\"scope\":\"account\"," +
                "\"accountSelection\":\"auto\",\"fetchedAt\":\(nowEpoch),\"expiresAt\":\(nowEpoch + 600),\"source\":\"test\"," +
                "\"plan\":\"Pro\",\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\"}]," +
                "\"details\":{\"coverage\":\"quota snapshots only\",\"dailyAttribution\":\"skipped (--limits-only)\"}}"
            let secondFullJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(isoNow)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":5678," +
                "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"anthropic\",\"scope\":\"account\"," +
                "\"accountSelection\":\"auto\",\"fetchedAt\":\(nowEpoch),\"expiresAt\":\(nowEpoch + 600),\"source\":\"test\"," +
                "\"plan\":\"Pro\",\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\"}]}"

            let mockWatcher = MockHermesFileWatcher()
            let modeExec = ModeRecordingExecutor([
                CollectorOutcome(kind: .success(jsonData(initialFullJSON)), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(limitsOnlyJSON)), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(secondFullJSON)), elapsed: 0.01),
            ])
            let mWatch = await MainActor.run {
                UsageModel(
                    executor: modeExec,
                    collectorTimeout: 5,
                    fileWatcher: mockWatcher,
                    limitsDebounceInterval: 0.10,
                    fullDebounceInterval: 0.35
                )
            }
            _ = await drainModel(mWatch)
            expect(mockWatcher.startCount == 1, "UsageModel starts injected HermesFileWatcher")
            expect(modeExec.modes == [.full] && mWatch.fallbackTimerResetCount == 1,
                   "initial full load resets fallback timer once, got modes=\(modeExec.modes) resets=\(mWatch.fallbackTimerResetCount)")

            // Burst of 3 usage-export events debounces into ONE .limitsOnly run that preserves local stats
            mockWatcher.emit(.usageExportOnly)
            mockWatcher.emit(.usageExportOnly)
            mockWatcher.emit(.usageExportOnly)
            let limitsDeadline = Date().addingTimeInterval(3)
            while Date() < limitsDeadline {
                let loading = await MainActor.run { mWatch.isLoading }
                if modeExec.modes.count >= 2 && !loading { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            _ = await drainModel(mWatch)
            expect(modeExec.modes == [.full, .limitsOnly],
                   "usage-export burst debounced into single .limitsOnly run, got \(modeExec.modes)")
            expect(mWatch.record?.todayTotalTokens == 1234 && mWatch.effectiveAccounts.count == 1 && mWatch.effectiveAccounts.first?.provider == "anthropic",
                   ".limitsOnly updated accounts without clobbering local todayTotalTokens (got \(mWatch.record?.todayTotalTokens ?? -1), accts=\(mWatch.effectiveAccounts.count))")
            expect(mWatch.fallbackTimerResetCount == 1,
                   ".limitsOnly did NOT reset fallback refresh timer (resets=\(mWatch.fallbackTimerResetCount))")

            // .localStore followed rapidly by .usageExportOnly promotes to ONE .full refresh
            mockWatcher.emit(.localStore)
            mockWatcher.emit(.usageExportOnly)
            let fullDeadline = Date().addingTimeInterval(3)
            while Date() < fullDeadline {
                let loading = await MainActor.run { mWatch.isLoading }
                if modeExec.modes.count >= 3 && !loading { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            _ = await drainModel(mWatch)
            expect(modeExec.modes == [.full, .limitsOnly, .full],
                   ".localStore dominates .usageExportOnly during debounce window, got \(modeExec.modes)")
            expect(mWatch.record?.todayTotalTokens == 5678 && mWatch.fallbackTimerResetCount == 2,
                   "event-driven full refresh updated local stats and reset fallback timer (resets=\(mWatch.fallbackTimerResetCount))")

            // Coalesced pendingRefresh dirty flag while isLoading == true (.full dominates .limitsOnly)
            let coalExec = ModeRecordingExecutor([
                CollectorOutcome(kind: .success(jsonData(initialFullJSON)), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(secondFullJSON)), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(limitsOnlyJSON)), elapsed: 0.01),
            ], blockOnCall: 1)
            let mCoal = await MainActor.run { UsageModel(executor: coalExec, collectorTimeout: 5) }
            let entered1 = await coalExec.waitForBlockedCall(timeoutSeconds: 2)
            expect(entered1, "coalescing test blocked in call 1")
            await MainActor.run {
                mCoal.refreshLimitsOnly()
                mCoal.refresh()
                mCoal.refreshLimitsOnly()
            }
            let pendingMid = await MainActor.run { mCoal.pendingRefresh }
            expect(pendingMid == .full, "pendingRefresh coalesces .limitsOnly + .full -> .full (got \(String(describing: pendingMid)))")
            coalExec.releaseBlockedCall.signal()
            // Wait until both call 1 and trailing call 2 complete
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                let loading = await MainActor.run { mCoal.isLoading }
                if coalExec.modes.count >= 2 && !loading { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            expect(coalExec.modes == [.full, .full] && mCoal.record?.todayTotalTokens == 5678,
                   "releasing active refresh immediately drained ONE coalesced trailing .full pass, got \(coalExec.modes)")

            // Clean teardown stops watcher and cancels pending debounce on deinit
            let tdWatcher = MockHermesFileWatcher()
            weak var weakTDModel: UsageModel?
            let tdExec = ModeRecordingExecutor([
                CollectorOutcome(kind: .success(jsonData(initialFullJSON)), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(secondFullJSON)), elapsed: 0.01),
            ])
            do {
                let mTD = await MainActor.run {
                    UsageModel(
                        executor: tdExec,
                        collectorTimeout: 5,
                        fileWatcher: tdWatcher,
                        limitsDebounceInterval: 0.25,
                        fullDebounceInterval: 0.25
                    )
                }
                weakTDModel = mTD
                _ = await drainModel(mTD)
                tdWatcher.emit(.localStore)
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            expect(weakTDModel == nil && tdWatcher.stopCount >= 1,
                   "UsageModel deinit stopped watcher cleanly (stopCount=\(tdWatcher.stopCount), deallocated=\(weakTDModel == nil))")
            expect(tdExec.modes == [.full],
                   "UsageModel deinit cancelled pending debounced refresh (modes=\(tdExec.modes))")
        }

        print("Realtime: quota boundary timer triggers lightweight --limits-only re-read automatically")
        do {
            let now = Date()
            let nowEpoch = now.timeIntervalSince1970
            let isoNow = ISO8601DateFormatter().string(from: now)
            let todayStr = calendarDayString(from: now)

            let soonExpiringJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(isoNow)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":777," +
                "\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\",\"accountSelection\":\"auto\"," +
                "\"fetchedAt\":\(nowEpoch - 599),\"expiresAt\":\(nowEpoch + 0.15),\"source\":\"test\",\"plan\":\"Pro\"," +
                "\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\",\"remainingUsd\":5.0,\"currency\":\"USD\"}]}"
            let renewedLimitsJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":false," +
                "\"updatedAt\":\"\(isoNow)\",\"accounts\":[{\"schemaVersion\":1,\"provider\":\"nous\",\"scope\":\"account\"," +
                "\"accountSelection\":\"auto\",\"fetchedAt\":\(nowEpoch + 1),\"expiresAt\":\(nowEpoch + 601),\"source\":\"test\"," +
                "\"plan\":\"Pro\",\"windows\":[],\"available\":true,\"status\":\"observed\",\"accessStatus\":\"allowed\",\"remainingUsd\":9.75,\"currency\":\"USD\"}]}"

            let qbExec = ModeRecordingExecutor([
                CollectorOutcome(kind: .success(jsonData(soonExpiringJSON)), elapsed: 0.01),
                CollectorOutcome(kind: .success(jsonData(renewedLimitsJSON)), elapsed: 0.01),
            ])
            let mQB = await MainActor.run { UsageModel(executor: qbExec, collectorTimeout: 5) }
            _ = await drainModel(mQB)
            let tickBefore = await MainActor.run { mQB.displayTick }

            // Wait for the 0.15s expiresAt boundary timer to fire automatically
            let waitDeadline = Date().addingTimeInterval(2.5)
            while Date() < waitDeadline {
                let loading = await MainActor.run { mQB.isLoading }
                if qbExec.modes.count >= 2 && !loading { break }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            let tickAfter = await MainActor.run { mQB.displayTick }
            expect(qbExec.modes == [.full, .limitsOnly],
                   "quota boundary timer triggered --limits-only refresh automatically, got \(qbExec.modes)")
            expect(tickAfter > tickBefore, "quota boundary timer also bumped displayTick (\(tickBefore) -> \(tickAfter))")
            expect(mQB.effectiveAccounts.first?.remainingUsd == 9.75 && mQB.record?.todayTotalTokens == 777,
                   "boundary --limits-only refreshed credit to $9.75 while preserving local todayTotalTokens=777")
        }

        print("UI accuracy: ModelUsage.isPartiallyObserved & totalsTokensDisplay avoid false-positive ≥ from optional cache/reasoning")
        do {
            // Provider without cache reporting: input + output present, cacheRead/cacheWrite nil
            let noCacheModel = ModelUsage(inputTokens: 1200, outputTokens: 300, cacheReadInputTokens: nil, cacheCreationInputTokens: nil)
            expect(!noCacheModel.isPartiallyObserved, "missing optional cacheRead/cacheWrite alone does NOT mark model partially observed")
            expect(modelRowTotalText(recordedTotal: 1500, mu: noCacheModel) == "1.5k",
                   "no-cache model renders exact '1.5k' without false ≥, got '\(modelRowTotalText(recordedTotal: 1500, mu: noCacheModel))'")

            // Partial optional components only (cache/reasoning) do NOT taint total, while component cell keeps ≥
            let optPartialModel = ModelUsage(
                inputTokens: 1200, outputTokens: 300,
                cacheReadInputTokens: 200, cacheCreationInputTokens: nil,
                reasoningTokens: 50,
                partialComponents: ["cacheReadInputTokens", "reasoningTokens"]
            )
            expect(!optPartialModel.isPartiallyObserved && optPartialModel.hasPartialComponent && !optPartialModel.hasPartialCoreComponent,
                   "optional-only partialComponents do not taint ModelUsage.isPartiallyObserved")
            expect(modelRowTotalText(recordedTotal: 1700, mu: optPartialModel) == "1.7k",
                   "optional-only partialComponents model renders '1.7k', got '\(modelRowTotalText(recordedTotal: 1700, mu: optPartialModel))'")
            expect(modelComponentDisplay(optPartialModel.cacheReadInputTokens, partial: optPartialModel.isComponentPartial("cacheReadInputTokens")) == "≥ 200",
                   "individual partial cache component still displays '≥ 200'")

            // details.totals.partialTokens == false is NOT tainted by optional cache/reasoning partialComponents
            let cleanTotalsOptPartialRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"modelUsage\":{\"m1\":{\"inputTokens\":1200,\"outputTokens\":300,\"cacheReadInputTokens\":200," +
                "\"cacheCreationInputTokens\":null,\"reasoningTokens\":50,\"partialComponents\":[\"cacheReadInputTokens\",\"reasoningTokens\"]}}," +
                "\"details\":{\"totals\":{\"tokens\":1700,\"partialTokens\":false,\"calls\":5}}}"
            ))
            let totDisp = totalsTokensDisplay(cleanTotalsOptPartialRec)
            expect(totDisp.value == "1.7k" && !totDisp.isPartial,
                   "totalsTokensDisplay does NOT taint chip when details.totals.partialTokens == false, got '\(totDisp.value)' partial=\(totDisp.isPartial)")
            let receipt = formatUsageReceipt(cleanTotalsOptPartialRec, loadState: .success, launchScope: .appDefaultRoot)
            expect(receipt.contains("Recorded history: 1,700 tokens") && !receipt.contains("Recorded history: at least"),
                   "formatUsageReceipt does NOT taint Recorded history when partialTokens == false")
        }

        print("UI accuracy: cross-surface cost fidelity (actualUsd headline, provider/workload ≥ unknown-cost qualifiers)")
        do {
            // Actual-cost-only record: totalsSection headline surfaces actualUsd as "Actual USD" (never "—" + false "Cost unavailable")
            let actualOnlyRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{\"openrouter\":{\"tokens\":50000,\"estimatedCostUsd\":null,\"actualCostUsd\":4.25}}," +
                "\"details\":{\"providerKeySpace\":\"canonical\"," +
                "\"totals\":{\"tokens\":50000,\"calls\":12,\"estimatedUsd\":null,\"actualUsd\":4.25,\"latestStatusRows\":{\"actual\":4,\"unknown\":0}}," +
                "\"providers\":{\"openrouter\":{\"tokens\":50000,\"estimatedUsd\":null,\"actualUsd\":4.25,\"latestStatusRows\":{\"actual\":4,\"unknown\":0}}}," +
                "\"tasks\":{\"coding\":{\"tokens\":50000,\"calls\":12,\"estimatedUsd\":null,\"actualUsd\":4.25,\"latestStatusRows\":{\"actual\":4,\"unknown\":0}}}}}"
            ))
            expect(totalsCostChipLabel(actualOnlyRec) == "Actual USD", "actual-only headline chip label is 'Actual USD'")
            expect(totalsCostChipText(actualOnlyRec) == "$4.25", "actual-only headline chip text is '$4.25', got '\(totalsCostChipText(actualOnlyRec))'")
            expect(totalsCostChipHelp(actualOnlyRec).contains("Recorded actual: $4.25"), "actual-only headline help names actual cost")
            expect(!shouldShowCostUnavailableLegend(actualOnlyRec), "actual-only record suppresses false '— Cost unavailable; not zero' legend")
            expect(!hasNilWorkloadCost(actualOnlyRec), "actual-only workload does not trigger hasNilWorkloadCost")

            // Actual-cost-only WITH unknown rows qualifies with ≥
            let actualPartialRec = try! JSONDecoder().decode(UsageRecord.self, from: jsonData(
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"providerUsage\":{\"openrouter\":{\"tokens\":50000,\"estimatedCostUsd\":null,\"actualCostUsd\":4.259}}," +
                "\"details\":{\"providerKeySpace\":\"canonical\"," +
                "\"totals\":{\"tokens\":50000,\"calls\":12,\"estimatedUsd\":null,\"actualUsd\":4.259,\"latestStatusRows\":{\"actual\":3,\"unknown\":2}}," +
                "\"providers\":{\"openrouter\":{\"tokens\":50000,\"estimatedUsd\":null,\"actualUsd\":4.259,\"latestStatusRows\":{\"actual\":3,\"unknown\":2}}}," +
                "\"tasks\":{\"coding\":{\"tokens\":50000,\"calls\":12,\"estimatedUsd\":null,\"actualUsd\":4.259,\"latestStatusRows\":{\"actual\":3,\"unknown\":2}}}}}"
            ))
            expect(totalsCostChipText(actualPartialRec) == "≥ $4.25",
                   "actual-only with unknown rows floors to '≥ $4.25', got '\(totalsCostChipText(actualPartialRec))'")
            expect(totalsCostChipHelp(actualPartialRec).contains("2 usage rows with unknown cost"),
                   "actual-only partial help names unknown row count")

            // Provider cost qualification when latestStatusRows["unknown"] > 0
            let orBreak = resolveProviderCostBreakdown(rec: actualPartialRec, providerName: "openrouter", usage: actualPartialRec.providerUsage!["openrouter"]!)
            expect(orBreak.unknownCostRows == 2, "resolveProviderCostBreakdown captures unknownCostRows == 2")
            let orDisp = providerCostDisplay(estimatedUsd: orBreak.estimatedUsd, actualUsd: orBreak.actualUsd, unknownCostRows: orBreak.unknownCostRows)
            expect(orDisp.value == "≥ $4.25" && orDisp.sublabel == "actual" && orDisp.help.contains("2 usage rows with unknown cost"),
                   "provider with unknown rows qualifies actual cost as '≥ $4.25' (actual), got '\(orDisp)'")
            let orAx = formatProviderAccessibilitySummary(
                providerName: "openrouter", usage: actualPartialRec.providerUsage!["openrouter"]!,
                costUsd: orBreak.estimatedUsd, actualUsd: orBreak.actualUsd, unknownCostRows: orBreak.unknownCostRows
            )
            expect(orAx.contains("Actual cost at least $4.25 (2 usage rows with unknown cost)"),
                   "provider AX qualifies partial actual cost, got '\(orAx)'")

            // Estimated-only provider with unknown rows qualifies as "≥ $5.00"
            let estPartialDisp = providerCostDisplay(estimatedUsd: 5.009, actualUsd: nil, unknownCostRows: 1)
            expect(estPartialDisp.value == "≥ $5.00" && estPartialDisp.sublabel == nil && estPartialDisp.help.contains("1 usage row with unknown cost"),
                   "estimated provider with unknown rows qualifies as '≥ $5.00', got '\(estPartialDisp)'")

            // WorkloadEntry preserves actualUsd + latestStatusRows and renders consistently
            let tasks = sortedTaskEntries(actualPartialRec)
            expect(tasks.count == 1 && tasks[0].actualUsd == 4.259 && tasks[0].unknownCostRows == 2,
                   "sortedTaskEntries preserves actualUsd and latestStatusRows")
            let wCost = workloadCostDisplay(tasks[0])
            expect(wCost.value == "≥ $4.25" && wCost.sublabel == "actual" && wCost.help.contains("2 usage rows with unknown cost"),
                   "workloadCostDisplay surfaces actualUsd with ≥ partial qualifier, got '\(wCost)'")
            let wAx = formatWorkloadAccessibilitySummary(tasks[0])
            expect(wAx.contains("Actual cost at least $4.25 (2 usage rows with unknown cost)"),
                   "workload AX announces actual cost + unknown rows qualifier, got '\(wAx)'")
        }

        print("UI accuracy: menuBarWarning on isPartialCollection & skippedAccountCount, isDayStale(now:), stale-day cue")
        do {
            let today = Date()
            let todayStr = calendarDayString(from: today)
            let isoToday = ISO8601DateFormatter().string(from: today)
            let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: today)!
            let threeDaysLater = Calendar.current.date(byAdding: .day, value: 3, to: today)!

            // Partial collection triggers warning icon on both UsageModel.menuBarWarning and menuBarPresentation
            let partialJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(isoToday)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":145500," +
                "\"details\":{\"truncated\":true,\"warnings\":[\"usage_rows_capped\"],\"stores\":{\"found\":1,\"scanned\":1,\"failed\":0}}}"
            let mPart = await MainActor.run {
                UsageModel(executor: ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(partialJSON)), elapsed: 0.01)]), collectorTimeout: 5)
            }
            _ = await drainModel(mPart)
            expect(mPart.menuBarWarning, "UsageModel.menuBarWarning is true when isPartialCollection is true")
            let partPres = await MainActor.run { menuBarPresentation(model: mPart, now: today) }
            expect(partPres.symbolName == "exclamationmark.triangle.fill",
                   "menuBarPresentation shows warning triangle on isPartialCollection")

            // Optional-only missing_optional_tokens still stays calm
            let optOnlyJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(isoToday)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":145500," +
                "\"details\":{\"truncated\":true,\"warnings\":[\"missing_optional_tokens\"],\"stores\":{\"found\":1,\"scanned\":1,\"failed\":0}}}"
            let mOpt = await MainActor.run {
                UsageModel(executor: ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(optOnlyJSON)), elapsed: 0.01)]), collectorTimeout: 5)
            }
            _ = await drainModel(mOpt)
            expect(!mOpt.menuBarWarning, "UsageModel.menuBarWarning stays false on missing_optional_tokens-only")

            // menuBarPresentation(model:now:) uses model.isDayStale(now: now) instead of live Date() and adds concise stale-day cue
            let todayPres = await MainActor.run { menuBarPresentation(model: mOpt, now: today) }
            expect(todayPres.symbolName == "chart.bar.fill" && todayPres.statusText == "146k",
                   "same-day presentation is calm '146k', got '\(todayPres.statusText)'")
            let tomorrowPres = await MainActor.run { menuBarPresentation(model: mOpt, now: tomorrow) }
            expect(tomorrowPres.symbolName == "exclamationmark.triangle.fill" && tomorrowPres.statusText == "146k (yest)",
                   "menuBarPresentation(model:now: tomorrow) detects day-stale via injected now and shows '146k (yest)', got '\(tomorrowPres.statusText)'")
            let threeDayPres = await MainActor.run { menuBarPresentation(model: mOpt, now: threeDaysLater) }
            expect(threeDayPres.statusText == "146k (3d ago)",
                   "3-day stale menu bar statusText shows '146k (3d ago)', got '\(threeDayPres.statusText)'")

            // skippedAccountCount > 0 triggers UsageModel.menuBarWarning
            let skippedJSON =
                "{\"id\":\"hermes\",\"name\":\"Hermes Agent\",\"schemaVersion\":1,\"hasLocalStats\":true," +
                "\"updatedAt\":\"\(isoToday)\",\"accountingDate\":\"\(todayStr)\",\"todayTotalTokens\":100," +
                "\"accounts\":[{\"bad\":true}]}"
            let mSkip = await MainActor.run {
                UsageModel(executor: ScriptedExecutor([CollectorOutcome(kind: .success(jsonData(skippedJSON)), elapsed: 0.01)]), collectorTimeout: 5)
            }
            _ = await drainModel(mSkip)
            expect(mSkip.skippedAccountCount == 1 && mSkip.menuBarWarning,
                   "UsageModel.menuBarWarning is true when skippedAccountCount > 0")
        }

        print("UI accuracy: formatResetTime compound precision & dailyAttributionPresentation")
        do {
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let base = now.timeIntervalSince1970
            expect(formatResetTime(base + 59, now: now) == "<1m", "59s → '<1m'")
            expect(formatResetTime(base + 60, now: now) == "in 1m", "60s → 'in 1m'")
            expect(formatResetTime(base + 3599, now: now) == "in 59m", "3599s → 'in 59m'")
            expect(formatResetTime(base + 3600, now: now) == "in 1h", "3600s → 'in 1h'")
            expect(formatResetTime(base + 3660, now: now) == "in 1h 1m", "3660s → 'in 1h 1m'")
            expect(formatResetTime(base + 7199, now: now) == "in 1h 59m",
                   "7199s → 'in 1h 59m', got '\(formatResetTime(base + 7199, now: now))'")
            expect(formatResetTime(base + 7200, now: now) == "in 2h", "7200s → 'in 2h'")
            expect(formatResetTime(base + 86399, now: now) == "in 23h 59m",
                   "86399s → 'in 23h 59m', got '\(formatResetTime(base + 86399, now: now))'")
            expect(formatResetTime(base + 86400, now: now) == "in 1d", "86400s → 'in 1d'")
            expect(formatResetTime(base + 90000, now: now) == "in 1d 1h", "90000s → 'in 1d 1h'")
            expect(formatResetTime(base + 172799, now: now) == "in 1d 23h",
                   "172799s → 'in 1d 23h', got '\(formatResetTime(base + 172799, now: now))'")
            expect(formatResetTime(base + 172800, now: now) == "in 2d", "172800s → 'in 2d'")

            // dailyAttributionPresentation
            let exactAttr = dailyAttributionPresentation("local_delta_checkpoints")
            expect(exactAttr?.isExactCheckpoints == true && exactAttr?.subtitle == "Daily split: exact local delta checkpoints",
                   "exact local delta checkpoints presentation: \(String(describing: exactAttr))")
            expect(todaySectionHeader(dayLabel: "today", attribution: exactAttr) == "Today — local tokens",
                   "exact checkpoints updates Today header to 'Today — local tokens'")

            let mixedAttr = dailyAttributionPresentation("local_delta_checkpoints_with_fallback")
            expect(mixedAttr?.isExactCheckpoints == false && mixedAttr?.subtitle == "Daily split: local checkpoints + estimates",
                   "mixed checkpoints + fallback presentation: \(String(describing: mixedAttr))")
            expect(todaySectionHeader(dayLabel: "today", attribution: mixedAttr) == "Today — estimated tokens",
                   "mixed attribution keeps 'Today — estimated tokens' header")

            let msgAttr = dailyAttributionPresentation("estimated from assistant-message activity or row times")
            expect(msgAttr?.subtitle == "Daily split: estimated from message activity",
                   "assistant-message attribution presentation: \(String(describing: msgAttr))")

            let spanAttr = dailyAttributionPresentation("uniform_span")
            expect(spanAttr?.subtitle == "Daily split: estimated across session span",
                   "uniform span attribution presentation: \(String(describing: spanAttr))")

            expect(dailyAttributionPresentation("skipped (--limits-only)") == nil
                   && dailyAttributionPresentation(nil) == nil
                   && dailyAttributionPresentation("   ") == nil,
                   "skipped/nil/empty dailyAttribution returns nil")
        }

        let summary = counters.snapshot()
        print("")
        print("\(summary.passes) passed, \(summary.failures) failed")
        exit(summary.failures == 0 ? 0 : 1)
    }
}
