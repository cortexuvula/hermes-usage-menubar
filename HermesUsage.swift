import SwiftUI
import AppKit
import CoreServices
import Darwin

// MARK: - Models (mirrors collector/hermes-usage.py JSON record)

/// Lossy wrapper for array elements so one malformed AccountSnapshot never
/// fails decoding of local usage metrics or other valid accounts (#5.2).
/// Because `init(from:)` catches decoding failures without rethrowing, the
/// enclosing UnkeyedDecodingContainer always advances by exactly one element.
private struct LossyDecodableElement<Element: Decodable>: Decodable {
    let value: Element?

    init(from decoder: Decoder) throws {
        do {
            self.value = try Element(from: decoder)
        } catch {
            self.value = nil
        }
    }
}

/// Decode an optional `accounts` array lossily per element, returning both the
/// valid elements and the count of skipped/malformed entries (#5.2).
private func decodeLossyAccounts<K: CodingKey>(
    from container: KeyedDecodingContainer<K>,
    forKey key: K
) -> (accounts: [AccountSnapshot]?, skippedCount: Int) {
    guard container.contains(key) else {
        return (nil, 0)
    }
    if (try? container.decodeNil(forKey: key)) == true {
        return (nil, 0)
    }
    guard var arr = try? container.nestedUnkeyedContainer(forKey: key) else {
        // Malformed non-array value for `accounts`: preserve local usage and report drift.
        return ([], 1)
    }
    var decoded: [AccountSnapshot] = []
    var skipped = 0
    while !arr.isAtEnd {
        let beforeIndex = arr.currentIndex
        if let elem = try? arr.decode(LossyDecodableElement<AccountSnapshot>.self) {
            if let snap = elem.value {
                decoded.append(snap)
            } else {
                skipped += 1
            }
        } else {
            skipped += 1
            if arr.currentIndex == beforeIndex {
                break
            }
        }
    }
    return (decoded, skipped)
}

struct UsageRecord: Codable {
    let id: String?
    let name: String?
    let schemaVersion: Int?
    let updatedAt: String?
    /// Local accounting calendar date (YYYY-MM-DD) captured once per collector run.
    let accountingDate: String?
    let hasLocalStats: Bool?
    let todayPrompts: Int?
    let todaySessions: Int?
    let todayTotalTokens: Int?
    /// True when today's observed token total omits missing-token rows (R3 #3).
    let todayTokensPartial: Bool?
    let todayTokensByModel: [String: Int]?
    let recentDays: [RecentDay]?
    let totalPrompts: Int?
    let totalSessions: Int?
    let activeDays: Int?
    let modelUsage: [String: ModelUsage]?
    let providerUsage: [String: ProviderUsage]?
    let details: Details?
    /// B6: Account quota snapshots from collector. Empty array means no
    /// snapshot available (not that plugin is uninstalled or access denied).
    /// Nullable to handle records from older collectors.
    let accounts: [AccountSnapshot]?
    /// #5.2: Number of malformed account entries skipped during lossy decoding.
    let skippedAccountCount: Int

    private enum CodingKeys: String, CodingKey {
        case id, name, schemaVersion, updatedAt, accountingDate, hasLocalStats
        case todayPrompts, todaySessions, todayTotalTokens, todayTokensPartial, todayTokensByModel
        case recentDays, totalPrompts, totalSessions, activeDays
        case modelUsage, providerUsage, details, accounts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id)
        self.name = try c.decodeIfPresent(String.self, forKey: .name)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        self.accountingDate = try c.decodeIfPresent(String.self, forKey: .accountingDate)
        self.hasLocalStats = try c.decodeIfPresent(Bool.self, forKey: .hasLocalStats)
        self.todayPrompts = try c.decodeIfPresent(Int.self, forKey: .todayPrompts)
        self.todaySessions = try c.decodeIfPresent(Int.self, forKey: .todaySessions)
        self.todayTotalTokens = try c.decodeIfPresent(Int.self, forKey: .todayTotalTokens)
        self.todayTokensPartial = try c.decodeIfPresent(Bool.self, forKey: .todayTokensPartial)
        self.todayTokensByModel = try c.decodeIfPresent([String: Int].self, forKey: .todayTokensByModel)
        self.recentDays = try c.decodeIfPresent([RecentDay].self, forKey: .recentDays)
        self.totalPrompts = try c.decodeIfPresent(Int.self, forKey: .totalPrompts)
        self.totalSessions = try c.decodeIfPresent(Int.self, forKey: .totalSessions)
        self.activeDays = try c.decodeIfPresent(Int.self, forKey: .activeDays)
        self.modelUsage = try c.decodeIfPresent([String: ModelUsage].self, forKey: .modelUsage)
        self.providerUsage = try c.decodeIfPresent([String: ProviderUsage].self, forKey: .providerUsage)
        self.details = try c.decodeIfPresent(Details.self, forKey: .details)
        let lossy = decodeLossyAccounts(from: c, forKey: .accounts)
        self.accounts = lossy.accounts
        self.skippedAccountCount = lossy.skippedCount
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(schemaVersion, forKey: .schemaVersion)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(accountingDate, forKey: .accountingDate)
        try c.encodeIfPresent(hasLocalStats, forKey: .hasLocalStats)
        try c.encodeIfPresent(todayPrompts, forKey: .todayPrompts)
        try c.encodeIfPresent(todaySessions, forKey: .todaySessions)
        try c.encodeIfPresent(todayTotalTokens, forKey: .todayTotalTokens)
        try c.encodeIfPresent(todayTokensPartial, forKey: .todayTokensPartial)
        try c.encodeIfPresent(todayTokensByModel, forKey: .todayTokensByModel)
        try c.encodeIfPresent(recentDays, forKey: .recentDays)
        try c.encodeIfPresent(totalPrompts, forKey: .totalPrompts)
        try c.encodeIfPresent(totalSessions, forKey: .totalSessions)
        try c.encodeIfPresent(activeDays, forKey: .activeDays)
        try c.encodeIfPresent(modelUsage, forKey: .modelUsage)
        try c.encodeIfPresent(providerUsage, forKey: .providerUsage)
        try c.encodeIfPresent(details, forKey: .details)
        try c.encodeIfPresent(accounts, forKey: .accounts)
    }
}

/// Lightweight envelope decoder used as fallback when full UsageRecord decoding
/// fails (e.g., an overflowing local token aggregate) so independently valid
/// quota observations are still preserved. Decodes `accounts` lossily (#5.2).
struct QuotaFallbackEnvelope: Codable {
    let id: String?
    let name: String?
    let schemaVersion: Int?
    let hasLocalStats: Bool?
    let accounts: [AccountSnapshot]?
    let skippedAccountCount: Int

    private enum CodingKeys: String, CodingKey {
        case id, name, schemaVersion, hasLocalStats, accounts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id)
        self.name = try c.decodeIfPresent(String.self, forKey: .name)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        self.hasLocalStats = try c.decodeIfPresent(Bool.self, forKey: .hasLocalStats)
        let lossy = decodeLossyAccounts(from: c, forKey: .accounts)
        self.accounts = lossy.accounts
        self.skippedAccountCount = lossy.skippedCount
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(schemaVersion, forKey: .schemaVersion)
        try c.encodeIfPresent(hasLocalStats, forKey: .hasLocalStats)
        try c.encodeIfPresent(accounts, forKey: .accounts)
    }
}

struct RecentDay: Codable {
    let date: String
    /// Nullable when an aggregate saturates past Int64 bounds or day is cost-only.
    let messageCount: Int?
    /// True when this day had both observed and missing-token rows (R3 #3).
    let partial: Bool?

    init(date: String, messageCount: Int?, partial: Bool? = nil) {
        self.date = date
        self.messageCount = messageCount
        self.partial = partial
    }
}

struct ModelUsage: Codable {
    let inputTokens: Int?
    let outputTokens: Int?
    let cacheReadInputTokens: Int?
    let cacheCreationInputTokens: Int?
    /// Additive per-model reasoning tokens from collector (#6.6 / #5.8).
    let reasoningTokens: Int?
    /// Keys of components that had at least one NULL row alongside observed
    /// rows when aggregated across rows/stores (R2 #8).
    let partialComponents: [String]?

    init(inputTokens: Int?,
         outputTokens: Int?,
         cacheReadInputTokens: Int?,
         cacheCreationInputTokens: Int?,
         reasoningTokens: Int? = nil,
         partialComponents: [String]? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadInputTokens = cacheReadInputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.reasoningTokens = reasoningTokens
        self.partialComponents = partialComponents
    }
}

struct ProviderUsage: Codable {
    let tokens: Int?
    let subscriptionTokens: Int?
    let estimatedCostUsd: Double?
    /// Additive per-provider actual USD cost from collector (#6.12).
    let actualCostUsd: Double?
    /// True when this provider's token total omits missing-token rows (R3 #3).
    let tokensPartial: Bool?

    init(tokens: Int?,
         subscriptionTokens: Int?,
         estimatedCostUsd: Double?,
         tokensPartial: Bool? = nil,
         actualCostUsd: Double? = nil) {
        self.tokens = tokens
        self.subscriptionTokens = subscriptionTokens
        self.estimatedCostUsd = estimatedCostUsd
        self.actualCostUsd = actualCostUsd
        self.tokensPartial = tokensPartial
    }
}

/// Additive store discovery/scan counts emitted by the collector (#6.15).
struct StoreCounts: Codable, Equatable {
    let found: Int
    let scanned: Int
    let failed: Int
}

struct Details: Codable {
    let totals: Totals?
    let truncated: Bool?
    /// True when one or more integer aggregates exceeded shared Int64 bounds.
    let saturated: Bool?
    /// Additive typed warning codes from the collector (#6.15 / #5.4 / Blind Spot #3).
    let warnings: [String]?
    /// Additive store scan counts from the collector (#6.15).
    let stores: StoreCounts?
    /// "canonical" when emitted by the unified-key collector (exact lookup);
    /// nil for legacy records that require client-side key normalization.
    let providerKeySpace: String?
    /// Per-provider detail buckets with nullable cost fields (R3).
    /// Keyed by cleaned provider name, matching providerUsage keys.
    let providers: [String: ProviderDetail]?
    /// B2: Per-task detail buckets. Keys are collector-generated labels
    /// (e.g., "ordinary", "unknown", "other") or explicit task strings.
    /// Nullable to handle records from older collectors or missing data.
    let tasks: [String: ProviderDetail]?
    /// B5: Scope and coverage metadata from collector.
    /// scope: "device" (intended scope, not proven complete coverage)
    /// coverage: "bounded local history"
    /// dailyAttribution: description of how daily totals are attributed
    let scope: String?
    let coverage: String?
    let dailyAttribution: String?
}

// MARK: - B6: Account quota snapshots

/// B6: Per-provider quota window from collector's account snapshot.
/// Mirrors quota_io.py window shape: {label, usedPercent, remainingPercent, resetAt}.
struct AccountWindow: Codable {
    let label: String
    let usedPercent: Double
    let remainingPercent: Double
    let resetAt: Double?  // Unix timestamp, nil if no reset scheduled
}

/// B6: Account quota snapshot from collector.
/// Mirrors quota_io.py record shape with TTL-based freshness (600s).
/// Preserves distinct states: unknown, zero, unavailable, denied, expired.
struct AccountSnapshot: Codable {
    let schemaVersion: Int
    let provider: String
    let scope: String
    let accountSelection: String
    let fetchedAt: Double
    let expiresAt: Double
    let source: String
    let plan: String
    let windows: [AccountWindow]
    let available: Bool
    let status: String  // "observed" or "unavailable"
    let accessStatus: String  // "unknown", "allowed", "denied", "member-cap-exceeded"
    let remainingUsd: Double?  // Only for nous provider with currency="USD"
    let currency: String?
}

/// Mirrors the collector's new_detail_bucket() for per-provider groups.
/// Nullable fields preserve "not observed" vs "observed zero" (R3).
struct ProviderDetail: Codable {
    let rows: Int?
    let calls: Int?
    let unknownCallRows: Int?
    let tokens: Int?
    let partialTokens: Bool?
    let reasoning: Int?
    let cacheRead: Int?
    let cacheWrite: Int?
    let estimatedUsd: Double?
    let actualUsd: Double?
    let latestStatusRows: [String: Int]?
}

struct Totals: Codable {
    let rows: Int?
    let calls: Int?
    let unknownCallRows: Int?
    let tokens: Int?
    /// True when the recorded token subtotal omits missing-token rows (R3 #3).
    let partialTokens: Bool?
    let reasoning: Int?
    let cacheRead: Int?
    /// Additive aggregate cache-write token count from collector (#6.6 / #5.8).
    let cacheWrite: Int?
    let estimatedUsd: Double?
    let actualUsd: Double?
    /// B3: Row-status breakdown for accounting evidence.
    /// Keys: "estimated", "actual", "included", "unknown".
    let latestStatusRows: [String: Int]?
}

// MARK: - Formatting helpers

/// A8: compact token figure for space-constrained surfaces (menu bar,
/// chips, table rows). MEASURED contract — probes recorded on audit card
/// t_d11f2784, extended with the B (billion) band in Tier 3 (#5.16), pinned
/// by the A8 contract tests in Tests/I2ContractTests.swift.
///
/// - Bands, selected on the raw value: ≥1e9 → "%.1fB", ≥1e6 → "%.1fM",
///   ≥1e4 → "%.0fk", ≥1e3 → "%.1fk", else "%.0f".
/// - Tie rule: ties-to-even (printf semantics), observable because scaled
///   counts land exactly on display midpoints when n = 250×odd in the k
///   bands, 250,000×odd in the M band, or 250,000,000×odd in the B band:
///   1,250 → "1.2k", 2,250 → "2.2k", 1,250,000 → "1.2M", 2,250,000 → "2.2M",
///   1,250,000,000 → "1.2B", 2,250,000,000 → "2.2B".
/// - Error bound: nominal half-step rounding — ±50 in 1k–9,999, ±500 in
///   10k–999,999, ±50,000 in 1M–999,999,999, ±50,000,000 in the B band —
///   with possible additional floating-point error at extreme counts.
/// - Known seams: 9,999 → "10.0k" vs 10,000 → "10k"; 999,999 → "1000k" vs
///   1,000,000 → "1.0M"; 999,999,999 → "1000.0M" vs 1,000,000,000 → "1.0B".
///
/// Every surface that renders this compact figure must offer the exact
/// count on the same surface group — hover help, accessibility label, or
/// the copied receipt — via `exactTokens`/`tokenCountString`.
func compactTokens(_ n: Double) -> String {
    if n >= 1_000_000_000 { return String(format: "%.1fB", n / 1_000_000_000) }
    if n >= 1_000_000 { return String(format: "%.1fM", n / 1_000_000) }
    if n >= 10_000 { return String(format: "%.0fk", n / 1_000) }
    if n >= 1_000 { return String(format: "%.1fk", n / 1_000) }
    return String(format: "%.0f", n)
}

/// Qualified lower-bound compact token formatter (R2 #9 + #5.16): rounds DOWN
/// toward negative infinity using exact integer arithmetic at the same bands as
/// compactTokens so "≥ X" is always a true lower bound (e.g. 1,599 → "1.5k",
/// 1,599,999,999 → "1.5B", never rounding up).
func compactTokensFloor(_ n: Int) -> String {
    if n <= 0 { return "0" }
    if n >= 1_000_000_000 {
        let tenths = n / 100_000_000
        return "\(tenths / 10).\(tenths % 10)B"
    }
    if n >= 1_000_000 {
        let tenths = n / 100_000
        return "\(tenths / 10).\(tenths % 10)M"
    }
    if n >= 10_000 {
        return "\(n / 1_000)k"
    }
    if n >= 1_000 {
        let tenths = n / 100
        return "\(tenths / 10).\(tenths % 10)k"
    }
    return "\(n)"
}

/// Cost with a hard distinction between "not observed" and "known zero":
/// nil → "—", 0 → "$0.00".
func compactCost(_ n: Double?) -> String {
    guard let n = n, n.isFinite else { return "—" }
    if n == 0 { return "$0.00" }
    if n < 0.01 { return String(format: "$%.4f", n) }
    return String(format: "$%.2f", n)
}

/// Qualified lower-bound cost formatter: rounds toward negative infinity at the
/// display precision using decimal arithmetic so "≥ $X" is always a true lower
/// bound (e.g. $0.016 → "$0.01", never "$0.02", while exact $0.57 stays "$0.57").
func compactCostFloor(_ n: Double?) -> String {
    guard let n = n, n.isFinite else { return "—" }
    if n <= 0 { return "$0.00" }
    let scale = (n < 0.01) ? 4 : 2
    let posix = Locale(identifier: "en_US_POSIX")
    var decimal = Decimal(string: String(n), locale: posix) ?? Decimal(n)
    var rounded = Decimal()
    NSDecimalRound(&rounded, &decimal, scale, .down)
    let fmt = NumberFormatter()
    fmt.locale = posix
    fmt.numberStyle = .decimal
    fmt.usesGroupingSeparator = false
    fmt.minimumFractionDigits = scale
    fmt.maximumFractionDigits = scale
    let formatted = fmt.string(from: NSDecimalNumber(decimal: rounded))
        ?? (scale == 4 ? String(format: "%.4f", n) : String(format: "%.2f", n))
    return "$\(formatted)"
}

/// Exact localized count for hover help / accessibility, e.g. "3,234,511 tokens".
/// Integer-only: no Double overload exists. The NumberFormatter-based Double
/// path was removed because it rounds at ≥2^54 — all integral counts must
/// go through the Int overload below.

/// Plain localized token count without "tokens" suffix, for inline component lists.
///
/// Integer-exact: formats `NSNumber(value: Int)`. NumberFormatter's decimal
/// conversion of a Double-valued NSNumber rounds at ≥2^54 (its shortest
/// round-trip decimal for 2^55 is ...970 while the Double itself is exact),
/// so every integral count must go through this Int path. Proven by the
/// boundary tests in Tests/I2ContractTests.swift.
func tokenCountString(_ n: Int) -> String {
    // Manual grouping over String(n): NumberFormatter converts integer
    // NSNumbers through a double internally and rounds ODD values above
    // 2^53 (e.g. 9,007,199,254,740,993 -> ...992), so it cannot be used
    // for an exact integral display at any magnitude. Pinned by the
    // boundary tests in Tests/I2ContractTests.swift.
    //
    // Negative handling: the grouping loop counts '-' as a character, so
    // negatives with digit-count ≡ 0 (mod 3) get a spurious comma after
    // the sign (-123 → "-,123"). No model path produces negative counts,
    // but the function is ours and must be correct at every input.
    // Textual sign approach: drop the sign, group the magnitude, prepend.
    // Never negates n — negation traps on Int.min (overflow). Caught by
    // @turing/@codie at 0550703; this form avoids the trap they identified.
    let negative = n < 0
    let digits = negative ? String(String(n).dropFirst()) : String(n)
    var grouped = ""
    var inserted = 0
    for ch in digits.reversed() {
        if inserted > 0 && inserted % 3 == 0 {
            grouped.append(",")
        }
        grouped.append(ch)
        inserted += 1
    }
    let result = String(grouped.reversed())
    return negative ? "-" + result : result
}

/// Integer-exact "N tokens" string (hover helps, AX labels).
func exactTokens(_ n: Int) -> String {
    "\(tokenCountString(n)) tokens"
}

let dayParser: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = .autoupdatingCurrent
    return f
}()

let weekdayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "E"
    f.timeZone = .autoupdatingCurrent
    return f
}()

private final class LockedRelativeAgeFormatter: @unchecked Sendable {
    private let lock = NSLock()
    private let formatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    func localizedString(for date: Date, relativeTo referenceDate: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.localizedString(for: date, relativeTo: referenceDate)
    }
}

private let relativeAgeFormatter = LockedRelativeAgeFormatter()

/// Mirror of the collector's clean_provider() — strips whitespace before AND
/// after truncating to 32 characters, defaulting empty to 'local'. Used for
/// legacy detail-dictionary key normalization.
func cleanProvider(_ s: String) -> String {
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    let truncated = String(trimmed.prefix(32)).trimmingCharacters(in: .whitespacesAndNewlines)
    return truncated.isEmpty ? "local" : truncated
}

/// Compute the day-age label for a record timestamp.
/// Returns "today", "yesterday", "N days old", a YYYY-MM-DD date if ahead of
/// `now` (e.g. clock rollback / westward timezone travel), or "age unknown".
/// Uses startOfDay normalization to count calendar days, not elapsed 24-hour periods.
func dayAgeLabel(updatedAt: Date?, now: Date = Date()) -> String {
    guard let t = updatedAt else {
        return "age unknown"
    }
    let cal = Calendar.current
    let startT = cal.startOfDay(for: t)
    let startNow = cal.startOfDay(for: now)
    let days = cal.dateComponents([.day], from: startT, to: startNow).day ?? 0
    if days == 0 { return "today" }
    if days == 1 { return "yesterday" }
    if days < 0 { return dayParser.string(from: startT) }
    return "\(days) days old"
}

/// Day-stale prefix for footer age text, guarding negative day deltas.
func dayStaleFooterLabel(snapshotDay: Date, now: Date = Date()) -> String {
    let cal = Calendar.current
    let startT = cal.startOfDay(for: snapshotDay)
    let startNow = cal.startOfDay(for: now)
    let days = cal.dateComponents([.day], from: startT, to: startNow).day ?? 1
    if days == 1 { return "Yesterday's" }
    if days > 1 { return "\(days) days old" }
    return dayParser.string(from: startT)
}

// MARK: - R4: Snapshot date helpers for receipt

/// R4: Parse ISO 8601 date string to Date
func parseISODate(_ s: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: s) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: s)
}

/// R4: Format snapshot date as "today", "yesterday", or YYYY-MM-DD relative to `now`.
func formatSnapshotDay(_ date: Date, now: Date = Date()) -> String {
    let cal = Calendar.current
    let startD = cal.startOfDay(for: date)
    let startNow = cal.startOfDay(for: now)
    let days = cal.dateComponents([.day], from: startD, to: startNow).day ?? 0
    if days == 0 {
        return "today"
    } else if days == 1 {
        return "yesterday"
    } else {
        return dayParser.string(from: startD)
    }
}

/// Resolve the producer's collection timestamp (parsed `updatedAt`), falling
/// back to receipt time only for legacy records without a parseable timestamp.
func recordCollectedAt(_ rec: UsageRecord, fallbackReceivedAt: Date? = nil) -> Date? {
    if let updatedAt = rec.updatedAt, let parsed = parseISODate(updatedAt) {
        return parsed
    }
    return fallbackReceivedAt
}

/// Format a calendar day as "YYYY-MM-DD" in the given timezone (Gregorian).
func calendarDayString(from date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let comps = cal.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
}

/// Extract and validate the record's raw "YYYY-MM-DD" local accounting day string.
/// Retaining the raw calendar-day string avoids shifting a timezone-bound midnight Date
/// onto yesterday during westward timezone travel (#8.10).
func recordAccountingDateString(_ rec: UsageRecord) -> String? {
    guard let raw = rec.accountingDate, raw.count == 10 else { return nil }
    let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3,
          parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
          let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else {
        return nil
    }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    var comps = DateComponents()
    comps.year = year
    comps.month = month
    comps.day = day
    guard let date = cal.date(from: comps) else { return nil }
    let roundTrip = cal.dateComponents([.year, .month, .day], from: date)
    guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else { return nil }
    return raw
}

/// True when the retained snapshot's calendar day differs from `now`'s local calendar day.
/// Compares raw "YYYY-MM-DD" when present so westward timezone changes on the same calendar
/// day never falsely trigger day-staleness (#8.10).
func isCalendarDayStale(accountingDateString: String?,
                        updatedAt: Date?,
                        now: Date = Date(),
                        timeZone: TimeZone = .autoupdatingCurrent) -> Bool {
    let todayStr = calendarDayString(from: now, timeZone: timeZone)
    if let dayStr = accountingDateString {
        return dayStr != todayStr
    }
    guard let updatedAt else { return false }
    return calendarDayString(from: updatedAt, timeZone: timeZone) != todayStr
}

/// Resolve the record's local accounting day: explicit `accountingDate` first,
/// then producer `updatedAt` (for legacy records), then `fallbackReceivedAt`.
func recordAccountingDate(_ rec: UsageRecord, fallbackReceivedAt: Date? = nil) -> Date? {
    if let accDateStr = recordAccountingDateString(rec), let parsed = dayParser.date(from: accDateStr) {
        return Calendar.current.startOfDay(for: parsed)
    }
    if let collected = recordCollectedAt(rec, fallbackReceivedAt: fallbackReceivedAt) {
        return Calendar.current.startOfDay(for: collected)
    }
    return nil
}

// MARK: - B4: Aggregate reasoning helper

/// B4: Returns the aggregate reasoning token count when > 0, else nil.
/// Used to decide whether to show the "Total reasoning" chip in the totals
/// section. Never attributed to any specific model — it is a record-level
/// aggregate only.
func aggregateReasoning(_ rec: UsageRecord) -> Int? {
    guard let r = rec.details?.totals?.reasoning, r > 0 else { return nil }
    return r
}

// MARK: - Tier 3 (#5.8): Aggregate cache, subscription split, and activity context

/// #5.8: Aggregate cache-read (+ hit %) and cache-write summary from `details.totals`.
struct AggregateCacheSummary: Equatable {
    let cacheRead: Int?
    let cacheWrite: Int?
    /// Rounded percentage of `totals.tokens` when both `cacheRead > 0` and
    /// `totals.tokens >= cacheRead`, else nil.
    let hitPercent: Double?
    let rowLabel: String
    let displayValue: String
    let help: String
    let accessibilityLabel: String
}

/// #5.8: Build aggregate cache summary when `totals.cacheRead > 0` or `totals.cacheWrite > 0`.
func aggregateCacheSummary(_ rec: UsageRecord) -> AggregateCacheSummary? {
    guard let totals = rec.details?.totals else { return nil }
    let read = (totals.cacheRead ?? 0) > 0 ? totals.cacheRead : nil
    let write = (totals.cacheWrite ?? 0) > 0 ? totals.cacheWrite : nil
    guard read != nil || write != nil else { return nil }

    let isPartialTotals = totals.partialTokens == true
    var hitPercent: Double? = nil
    if let r = read, let total = totals.tokens, total > 0, r <= total {
        let pct = (Double(r) / Double(total) * 1000.0).rounded() / 10.0
        if pct.isFinite && pct >= 0 && pct <= 100 {
            hitPercent = pct
        }
    }

    let rowLabel: String
    if read != nil && write != nil {
        rowLabel = "Cache"
    } else if read != nil {
        rowLabel = "Cache read"
    } else {
        rowLabel = "Cache write"
    }

    var displayParts: [String] = []
    var helpParts: [String] = []
    var axParts: [String] = []

    if let r = read {
        if let pct = hitPercent, let total = totals.tokens {
            displayParts.append("\(compactTokens(Double(r))) (\(formatPercent(pct)))")
            let totalPhrase = isPartialTotals
                ? "at least \(tokenCountString(total)) recorded tokens"
                : "\(tokenCountString(total)) recorded tokens"
            helpParts.append("\(tokenCountString(r)) cache-read tokens (\(formatPercent(pct)) of \(totalPhrase))")
            axParts.append("Cache read \(exactTokens(r)), \(formatPercent(pct)) of \(totalPhrase)")
        } else {
            displayParts.append(compactTokens(Double(r)))
            helpParts.append("\(tokenCountString(r)) cache-read tokens")
            axParts.append("Cache read \(exactTokens(r))")
        }
    }
    if let w = write {
        if read != nil {
            displayParts.append("\(compactTokens(Double(w))) write")
        } else {
            displayParts.append(compactTokens(Double(w)))
        }
        helpParts.append("\(tokenCountString(w)) cache-write tokens")
        axParts.append("Cache write \(exactTokens(w))")
    }

    return AggregateCacheSummary(
        cacheRead: read,
        cacheWrite: write,
        hitPercent: hitPercent,
        rowLabel: rowLabel,
        displayValue: displayParts.joined(separator: " · "),
        help: helpParts.joined(separator: "; "),
        accessibilityLabel: axParts.joined(separator: ", ")
    )
}

/// #5.8: Aggregate subscription-included token split across `providerUsage`.
struct AggregateSubscriptionSummary: Equatable {
    let subscriptionTokens: Int
    let nonSubscriptionTokens: Int?
    let subscriptionPercent: Double?
    let displayValue: String
    let help: String
    let accessibilityLabel: String
}

/// #5.8: Compute aggregate subscription-included token split when any provider
/// has `subscriptionTokens > 0`. Overflow-safe.
func aggregateSubscriptionSplit(_ rec: UsageRecord) -> AggregateSubscriptionSummary? {
    guard let providers = rec.providerUsage else { return nil }
    var subTotal = 0
    for usage in providers.values {
        guard let sub = usage.subscriptionTokens, sub > 0 else { continue }
        let (next, overflow) = subTotal.addingReportingOverflow(sub)
        if overflow { return nil }
        subTotal = next
    }
    guard subTotal > 0 else { return nil }

    let totalTokens = rec.details?.totals?.tokens
    if let total = totalTokens, total > 0, subTotal <= total {
        let nonSub = total - subTotal
        let pct = (Double(subTotal) / Double(total) * 1000.0).rounded() / 10.0
        let pctStr = formatPercent(pct)
        return AggregateSubscriptionSummary(
            subscriptionTokens: subTotal,
            nonSubscriptionTokens: nonSub,
            subscriptionPercent: pct,
            displayValue: "\(compactTokens(Double(subTotal))) (\(pctStr))",
            help: "\(exactTokens(subTotal)) subscription-included (\(pctStr)); \(exactTokens(nonSub)) non-subscription",
            accessibilityLabel: "Subscription tokens \(exactTokens(subTotal)), \(pctStr), \(exactTokens(nonSub)) non-subscription"
        )
    }

    return AggregateSubscriptionSummary(
        subscriptionTokens: subTotal,
        nonSubscriptionTokens: nil,
        subscriptionPercent: nil,
        displayValue: compactTokens(Double(subTotal)),
        help: "\(exactTokens(subTotal)) subscription-included",
        accessibilityLabel: "Subscription tokens \(exactTokens(subTotal))"
    )
}

/// #5.8: Collected-history activity context (`activeDays`, `totalSessions`, `totalPrompts`).
func historyActivitySummary(_ rec: UsageRecord) -> (text: String, help: String, accessibilityLabel: String)? {
    var parts: [String] = []
    if let d = rec.activeDays, d > 0 {
        parts.append("\(tokenCountString(d)) active \(d == 1 ? "day" : "days")")
    }
    if let s = rec.totalSessions, s > 0 {
        parts.append("\(tokenCountString(s)) \(s == 1 ? "session" : "sessions")")
    }
    if let p = rec.totalPrompts, p > 0 {
        parts.append("\(tokenCountString(p)) \(p == 1 ? "prompt" : "prompts")")
    }
    guard !parts.isEmpty else { return nil }
    let joinedCommas = parts.joined(separator: ", ")
    return (
        text: parts.joined(separator: " · "),
        help: "Collected history spans \(joinedCommas)",
        accessibilityLabel: "Collected history: \(joinedCommas)"
    )
}

/// #5.8: Per-provider subscription-token split badge and exact tooltip/AX wording.
func providerSubscriptionDisplay(_ usage: ProviderUsage) -> (sublabel: String, helpSuffix: String, accessibilitySuffix: String)? {
    guard let sub = usage.subscriptionTokens, sub > 0 else { return nil }
    let sublabel = "\(compactTokens(Double(sub))) sub"
    if let total = usage.tokens, total >= sub {
        let nonSub = total - sub
        let detail = "Includes \(exactTokens(sub)) subscription-included (\(exactTokens(nonSub)) non-subscription)"
        return (sublabel, detail, detail)
    }
    let detail = "Includes \(exactTokens(sub)) subscription-included"
    return (sublabel, detail, detail)
}

// MARK: - B6: Account quota helpers

/// B6: TTL for account quota observations (seconds). Collector validates
/// fetchedAt <= now < expiresAt <= fetchedAt + TTL, so this matches the
/// collector's window. The UI uses this to expire observations independently
/// while the menu is open.
let accountQuotaTTL: TimeInterval = 600

/// B6: Check if a snapshot is still fresh (within its TTL window).
/// Uses the snapshot's own expiresAt, not a re-fetch — refresh must not
/// extend observations or imply a provider fetch.
func isSnapshotFresh(_ snap: AccountSnapshot, now: Date = Date()) -> Bool {
    let nowEpoch = now.timeIntervalSince1970
    return nowEpoch < snap.expiresAt
}

/// B6: Format the remaining time until a snapshot expires.
/// Returns "fresh" if >5 min, "Nm" if <5 min, or "expired" if past TTL.
func snapshotFreshness(_ snap: AccountSnapshot, now: Date = Date()) -> String {
    let nowEpoch = now.timeIntervalSince1970
    let remaining = snap.expiresAt - nowEpoch
    if remaining <= 0 { return "expired" }
    if remaining < 300 {  // <5 min
        let mins = Int(remaining / 60)
        return mins == 0 ? "<1m" : "\(mins)m"
    }
    return "fresh"
}

/// B6: Format a reset time as a relative label.
/// Returns "<1m", "in Nm", "in Nh" / "in Nh Mm", "in Nd" / "in Nd Hh",
/// "reset passed" if past resetAt, or "Reset time unavailable" if resetAt is nil.
/// Preserves compound hours+minutes and days+hours so durations are never
/// integer-truncated by up to 2x (e.g. 7199s → "in 1h 59m", 172799s → "in 1d 23h").
///
/// Nil meaning (per quota_io.py): `if reset is None or reset > now: clean.append(...)`
/// retains windows with `reset is None` as valid observations. Nil therefore means
/// *timing data is missing*, not that no reset is scheduled. We render an explicit
/// "unavailable" label rather than an em dash that could imply certainty.
func formatResetTime(_ resetAt: Double?, now: Date = Date()) -> String {
    guard let resetAt = resetAt, resetAt.isFinite else { return "Reset time unavailable" }
    let nowEpoch = now.timeIntervalSince1970
    let remaining = resetAt - nowEpoch
    guard remaining.isFinite else { return "Reset time unavailable" }
    if remaining <= 0 { return "reset passed" }
    if remaining < 60 { return "<1m" }
    let totalMinutesDouble = floor(remaining / 60)
    guard totalMinutesDouble < Double(Int.max / 2) else { return "Reset time unavailable" }
    let totalMinutes = Int(totalMinutesDouble)
    if totalMinutes < 60 {
        return "in \(totalMinutes)m"
    }
    let totalHours = totalMinutes / 60
    let remMinutes = totalMinutes % 60
    if totalHours < 24 {
        return remMinutes == 0 ? "in \(totalHours)h" : "in \(totalHours)h \(remMinutes)m"
    }
    let days = totalHours / 24
    let remHours = totalHours % 24
    return remHours == 0 ? "in \(days)d" : "in \(days)d \(remHours)h"
}

/// B6: True when a window's resetAt has passed (reset is non-nil and <= now).
/// The producer drops `reset <= now` windows at collection time, but the UI holds
/// its own decoded copy — a window valid at collection can cross resetAt while the
/// popover stays open. Callers must not present the old remaining% as current when
/// this returns true.
func isWindowResetPassed(_ window: AccountWindow, now: Date = Date()) -> Bool {
    guard let resetAt = window.resetAt else { return false }
    return now.timeIntervalSince1970 >= resetAt
}

/// B6: Compose the per-window accessibility announcement for a quota window.
/// Second consumer of formatPercent/formatResetTime alongside the visual row;
/// extracted from accountAccessibilityLabel so the "no stale percentage in the
/// AX announcement" rule is enforced by tests (t_d5fa34be).
///
/// Branch order mirrors the visual path: a window whose resetAt crossed while
/// the popover was open must never announce its old remaining%. Strings are
/// byte-identical to the inline versions they replace.
func accountWindowAnnouncement(_ window: AccountWindow, now: Date = Date()) -> String {
    if isWindowResetPassed(window, now: now) {
        // Reset passed without recollection — don't announce stale allowance
        return "\(window.label) reset passed, awaiting re-observation"
    } else if window.resetAt == nil {
        // Timing data missing — separate phrasing from the visual label
        return "\(window.label) \(formatPercent(window.remainingPercent)) remaining, reset time unavailable"
    } else {
        return "\(window.label) \(formatPercent(window.remainingPercent)) remaining, resets \(formatResetTime(window.resetAt, now: now))"
    }
}

/// B6: Format a percentage as "N%" with one decimal if needed.
/// Guards non-finite and out-of-Int-range Doubles so malformed inputs never trap.
func formatPercent(_ p: Double) -> String {
    guard p.isFinite, abs(p) <= 1e15 else { return "—" }
    if p == floor(p) {
        return "\(Int(p))%"
    }
    return String(format: "%.1f%%", p)
}

/// Minimum cooldown (seconds) between account-expiry-triggered refreshes in
/// `refreshIfStale` so persistently expired retained snapshots do not spawn the
/// collector on every popover open (#8.2).
let accountStaleRefreshCooldown: TimeInterval = 60

/// True when any observed account snapshot has expired or has a window whose
/// resetAt has passed, so a local-only re-read can pick up fresher exports.
func hasStaleOrResetAccount(accounts: [AccountSnapshot], now: Date = Date()) -> Bool {
    accounts.contains { snap in
        !isSnapshotFresh(snap, now: now)
            || snap.windows.contains(where: { isWindowResetPassed($0, now: now) })
    }
}

/// Gate `hasStaleOrResetAccount` on either a newly crossed expiry/reset boundary
/// after `lastRefreshAt` or a minimum cooldown since `lastRefreshAt` (#8.2).
func shouldRefreshForStaleAccounts(accounts: [AccountSnapshot],
                                   lastRefreshAt: Date?,
                                   now: Date = Date(),
                                   cooldown: TimeInterval = accountStaleRefreshCooldown) -> Bool {
    guard hasStaleOrResetAccount(accounts: accounts, now: now) else { return false }
    guard let lastRefreshAt else { return true }
    if now.timeIntervalSince(lastRefreshAt) >= cooldown {
        return true
    }
    let lastEpoch = lastRefreshAt.timeIntervalSince1970
    let nowEpoch = now.timeIntervalSince1970
    for snap in accounts {
        if snap.expiresAt > lastEpoch && snap.expiresAt <= nowEpoch {
            return true
        }
        for window in snap.windows {
            if let resetAt = window.resetAt, resetAt > lastEpoch && resetAt <= nowEpoch {
                return true
            }
        }
    }
    return false
}

/// B6: Display label for a provider in the accounts section.
/// Reuses the same mapping as providersSection for consistency.
func accountProviderLabel(_ p: String) -> String {
    switch p {
    case "openai-codex": return "Codex"
    case "anthropic": return "Anthropic"
    case "nous": return "Nous"
    case "openrouter": return "OpenRouter"
    default: return p
    }
}

/// B6: Format the access status for display.
/// Only nous records carry denied/member-cap-exceeded inside the 600s window.
/// Other providers always show "unknown" or "allowed" — represent that
/// asymmetry faithfully rather than generalizing.
func formatAccessStatus(_ status: String, provider: String) -> String {
    switch status {
    case "denied": return "Access denied"
    case "member-cap-exceeded": return "Member cap exceeded"
    case "allowed": return "Allowed"
    case "unknown": return "—"
    default: return "—"
    }
}

/// B6: Check if a snapshot has an access restriction (denied or member-cap-exceeded).
/// Only meaningful for nous provider per quota_io.py.
func hasAccessRestriction(_ snap: AccountSnapshot) -> Bool {
    return snap.accessStatus == "denied" || snap.accessStatus == "member-cap-exceeded"
}

/// Shared access status display text for BOTH visual row and AX label (#16).
func accountAccessStatusDisplay(_ snap: AccountSnapshot) -> String? {
    if hasAccessRestriction(snap) {
        return formatAccessStatus(snap.accessStatus, provider: snap.provider)
    }
    if snap.accessStatus == "allowed" {
        return "Allowed"
    }
    return nil
}

/// Shared accessibility label for an account snapshot row (#9, #16, #36).
/// Built from the same plan, access status, windows, credit, and single `now`
/// timestamp as the visual row, never announcing expired or reset allowances.
func accountAccessibilityLabel(_ snap: AccountSnapshot, now: Date = Date()) -> String {
    var parts: [String] = [accountProviderLabel(snap.provider)]

    if let access = accountAccessStatusDisplay(snap) {
        parts.append(access)
    }

    if !snap.plan.isEmpty {
        parts.append(snap.plan)
    }

    if !isSnapshotFresh(snap, now: now) {
        parts.append("Quota snapshot expired")
        parts.append("Freshness: expired")
        return parts.joined(separator: ", ")
    }

    if snap.available {
        let hasWindows = !snap.windows.isEmpty
        let hasCredit = (snap.remainingUsd != nil && snap.currency == "USD")
        if hasWindows {
            for window in snap.windows {
                parts.append(accountWindowAnnouncement(window, now: now))
            }
        }
        if let usd = snap.remainingUsd, snap.currency == "USD" {
            parts.append("\(compactCost(usd)) remaining credit")
        }
        if !hasWindows && !hasCredit {
            parts.append("Quota unavailable")
        }
    } else {
        parts.append("Quota unavailable")
    }

    parts.append("Freshness: \(snapshotFreshness(snap, now: now))")

    return parts.joined(separator: ", ")
}

/// Earliest future boundary (window resetAt or snapshot expiresAt) across all
/// fresh account snapshots, used to schedule exact UI invalidation (#9).
func nextQuotaBoundary(accounts: [AccountSnapshot], now: Date = Date()) -> Date? {
    let nowEpoch = now.timeIntervalSince1970
    var earliest: Double?
    for snap in accounts where snap.expiresAt > nowEpoch {
        earliest = earliest.map { min($0, snap.expiresAt) } ?? snap.expiresAt
        for window in snap.windows {
            if let resetAt = window.resetAt, resetAt > nowEpoch {
                earliest = earliest.map { min($0, resetAt) } ?? resetAt
            }
        }
    }
    return earliest.map { Date(timeIntervalSince1970: $0) }
}

// MARK: - F5: Provider cost helpers

/// True when a provider's rows are accounted for exclusively by subscription-included
/// billing (no unknown-cost rows), so nil USD does not mean "unknown cost" (#11.3.1).
private func isProviderSubscriptionIncludedOnly(rec: UsageRecord,
                                                providerName: String,
                                                usage: ProviderUsage) -> Bool {
    if let providers = rec.details?.providers {
        let matching: [ProviderDetail]
        if rec.details?.providerKeySpace == "canonical" {
            matching = providers[providerName].map { [$0] } ?? []
        } else {
            matching = providers.keys.sorted().compactMap { key in
                cleanProvider(key) == providerName ? providers[key] : nil
            }
        }
        if !matching.isEmpty {
            let included = matching.reduce(0) { $0 + ($1.latestStatusRows?["included"] ?? 0) }
            let unknown = matching.reduce(0) { $0 + ($1.latestStatusRows?["unknown"] ?? 0) }
            if included > 0 && unknown == 0 {
                return true
            }
            if matching.contains(where: { $0.latestStatusRows != nil }) {
                return false
            }
        }
    }
    if let sub = usage.subscriptionTokens, sub > 0, let tok = usage.tokens, sub >= tok {
        return true
    }
    return false
}

/// True when a provider row has genuinely unknown cost: neither estimated nor
/// actual USD is observed, and the provider is not subscription-included (#11.3.1).
func isProviderCostUnknown(rec: UsageRecord, providerName: String, usage: ProviderUsage) -> Bool {
    let breakdown = resolveProviderCostBreakdown(rec: rec, providerName: providerName, usage: usage)
    if breakdown.estimatedUsd != nil || breakdown.actualUsd != nil {
        return false
    }
    return !isProviderSubscriptionIncludedOnly(rec: rec, providerName: providerName, usage: usage)
}

/// F5: True when any provider row has an unknown cost (so the legend should show
/// even when the aggregate is known). Does not misclassify actual-cost-only or
/// subscription-included providers as unknown cost (#11.3.1).
func hasNilProviderCost(_ rec: UsageRecord) -> Bool {
    guard let providerUsage = rec.providerUsage else { return false }
    return providerUsage.contains { name, usage in
        isProviderCostUnknown(rec: rec, providerName: name, usage: usage)
    }
}

/// Shared predicate for showing the "— Cost unavailable; not zero" legend in
/// `totalsSection` and contract tests (#6). Does not trigger falsely when
/// `estimatedUsd == nil` but `actualUsd != nil` is surfaced on the headline chip.
func shouldShowCostUnavailableLegend(_ rec: UsageRecord) -> Bool {
    let hasTotalsCost = (rec.details?.totals?.estimatedUsd != nil)
        || (rec.details?.totals?.actualUsd != nil)
    return !hasTotalsCost
        || hasNilProviderCost(rec)
        || hasNilWorkloadCost(rec)
}

// MARK: - t_d59ed1ce: qualified totals cost chip

/// t_d59ed1ce: True when the Collected-history "Est. USD" chip must be
/// qualified because at least one contributing provider's cost is unknown.
/// Owner ruling (B), 2026-10-21: reuse the F5 legend predicate so the chip
/// and the `:1854` legend can never disagree, plus the collector's own
/// status breakdown for the case where the provider-level fold is clean.
func hasUnknownCostContributor(_ rec: UsageRecord) -> Bool {
    if hasNilProviderCost(rec) { return true }
    return (rec.details?.totals?.latestStatusRows?["unknown"] ?? 0) > 0
}

/// Count for the qualified help text: usage rows when unknown status is positive,
/// otherwise unknown-cost providers. Callers must name the matching unit.
/// Excludes actual-cost-only and subscription-included providers (#11.3.1).
func unknownCostContributorCount(_ rec: UsageRecord) -> Int {
    if let unknown = rec.details?.totals?.latestStatusRows?["unknown"], unknown > 0 { return unknown }
    guard let providerUsage = rec.providerUsage else { return 0 }
    return providerUsage.count { name, usage in
        isProviderCostUnknown(rec: rec, providerName: name, usage: usage)
    }
}

/// Shared wording for the chip help and accounting-evidence disclosure.
func unknownCostRowsDescription(_ count: Int) -> String {
    "\(count) usage \(count == 1 ? "row" : "rows") with unknown cost"
}

/// t_86335d26: the unknown-contributor phrase shared by the chip help
/// (totalsCostChipHelp) and the clipboard receipt's Estimated-cost
/// qualifier, so the two surfaces can never drift apart. Count and unit
/// follow the chip's existing rule: latestStatusRows.unknown when positive,
/// else the count of nil-cost provider rows.
func unknownCostContributorPhrase(_ rec: UsageRecord) -> String {
    let count = unknownCostContributorCount(rec)
    if (rec.details?.totals?.latestStatusRows?["unknown"] ?? 0) > 0 {
        return unknownCostRowsDescription(count)
    }
    return "\(count) \(count == 1 ? "provider" : "providers") with unknown cost"
}

/// Chip label for the Collected-history USD total: switches to "Actual USD"
/// when only provider-reported `actualUsd` is observed (`estimatedUsd == nil`).
func totalsCostChipLabel(_ rec: UsageRecord) -> String {
    if rec.details?.totals?.estimatedUsd == nil && rec.details?.totals?.actualUsd != nil {
        return "Actual USD"
    }
    return "Est. USD"
}

/// t_d59ed1ce: Chip text for the Collected-history USD total.
/// Prefers `estimatedUsd` when present and surfaces `actualUsd` when
/// `estimatedUsd == nil && actualUsd != nil` (avoiding "—" for actual-cost-only
/// records). Gate false → compactCost unchanged (a genuine $0.00 stays "$0.00").
/// Gate true with a non-nil totals value → qualified "≥ $X" floored toward
/// negative infinity so the displayed figure is always a true lower bound.
func totalsCostChipText(_ rec: UsageRecord) -> String {
    if let n = rec.details?.totals?.estimatedUsd {
        return hasUnknownCostContributor(rec) ? "≥ \(compactCostFloor(n))" : compactCost(n)
    }
    if let actual = rec.details?.totals?.actualUsd {
        return hasUnknownCostContributor(rec) ? "≥ \(compactCostFloor(actual))" : compactCost(actual)
    }
    return compactCost(nil)
}

/// t_d59ed1ce: Help text for the Collected-history USD chip. When
/// qualifying, never claim a bare "Recorded estimate" — state that the shown
/// value is the sum of known providers only.
func totalsCostChipHelp(_ rec: UsageRecord) -> String {
    if let est = rec.details?.totals?.estimatedUsd {
        if hasUnknownCostContributor(rec) {
            return "Sum of known providers; \(unknownCostContributorPhrase(rec)) — total may be higher"
        }
        return "Recorded estimate: \(compactCost(est)); costs may be unreported by some providers"
    }
    if let actual = rec.details?.totals?.actualUsd {
        if hasUnknownCostContributor(rec) {
            return "Recorded actual sum of known providers; \(unknownCostContributorPhrase(rec)) — total may be higher"
        }
        return "Recorded actual: \(compactCost(actual)) (database observation; not invoice reconciliation)"
    }
    return "Cost unavailable; not zero — no estimate reported"
}

// MARK: - B2: Workload helpers (free functions for testability)

/// B2: Priority for task sorting (lower = appears first).
/// Collector-generated labels (ordinary, unknown, other) should appear last.
func taskSortPriority(_ name: String) -> Int {
    switch name {
    case "other": return 100
    case "unknown": return 90
    case "ordinary": return 80
    default: return 0
    }
}

/// B2: Format task label for display.
/// Collector-generated labels get neutral treatment; explicit task strings pass through.
func taskLabel(_ name: String) -> String {
    switch name {
    case "ordinary": return "Ordinary"
    case "unknown": return "Unknown"
    case "other": return "Other"
    default: return name
    }
}

// MARK: - B3: Accounting evidence helpers (free functions for testability)

/// B3: Format recorded cost with status context.
/// Shows the value and clarifies it's a database observation, not invoice reconciliation.
func formatRecordedCost(_ n: Double?) -> String {
    guard let n = n else { return "Recorded cost unavailable" }
    return "Recorded \(compactCost(n)); this is a database observation, not invoice reconciliation"
}

/// B3: Format row-status breakdown for accounting evidence.
/// Returns a human-readable summary of how many rows have each cost status.
func formatRowStatusBreakdown(_ statusRows: [String: Int]?) -> String? {
    guard let rows = statusRows, !rows.isEmpty else { return nil }

    var parts: [String] = []
    if let estimated = rows["estimated"], estimated > 0 {
        parts.append("\(estimated) with estimated cost")
    }
    if let actual = rows["actual"], actual > 0 {
        parts.append("\(actual) with actual cost")
    }
    if let included = rows["included"], included > 0 {
        parts.append("\(included) subscription-included")
    }
    if let unknown = rows["unknown"], unknown > 0 {
        parts.append(unknownCostRowsDescription(unknown))
    }

    return parts.isEmpty ? nil : parts.joined(separator: ", ")
}

/// B3: Format call-availability evidence.
/// Distinguishes between total calls and rows with missing call counts.
func formatCallAvailability(calls: Int?, unknownCallRows: Int?) -> String {
    let callsText: String
    if let calls = calls {
        let unit = calls == 1 ? "call" : "calls"
        callsText = "\(calls) reported \(unit)"
    } else {
        callsText = "Calls unavailable"
    }

    guard let unknown = unknownCallRows, unknown > 0 else {
        return callsText
    }

    let plural = unknown == 1 ? "row" : "rows"
    return "\(callsText); call count unavailable for \(unknown) usage \(plural)"
}

// MARK: - Tier 2: Saturation, typed warnings, store counts & account retention

/// #5.3: True when one or more integer aggregates exceeded Int64 bounds
/// (either via legacy `details.saturated == true` or typed `"counter_saturated"`).
func isRecordSaturated(_ rec: UsageRecord?) -> Bool {
    guard let details = rec?.details else { return false }
    if details.saturated == true { return true }
    return details.warnings?.contains("counter_saturated") == true
}

/// #5.3: Clear user-facing saturation notice shared across totals and receipt.
func saturationNoticeText() -> String {
    "Counter saturated — one or more totals exceeded the 64-bit integer limit."
}

/// #5.3: Nil-token help text that avoids misrepresenting 64-bit overflow as
/// unobserved data when saturation is active.
func nilTokenHelpText(saturated: Bool) -> String {
    saturated
        ? "Token count exceeded 64-bit limit (counter saturated)"
        : "Tokens not observed; not zero"
}

/// #5.4 / #6.15 / Blind Spot #3: Classification of collector warning codes,
/// store scan counts, and legacy `details.truncated` flag.
/// Separates real omission/error truncation from optional-component-only absence
/// (`["missing_optional_tokens"]`) so non-cache-reporting providers do not trigger
/// false-alarm "Partial local collection" banners.
struct CollectionWarningSummary: Equatable {
    let isPartialCollection: Bool
    let isOptionalTokensOnly: Bool
    let isSaturated: Bool
    let omissionWarnings: [String]
    let contextReasons: [String]
    let bannerText: String?
    let sectionNoticeText: String?
    let menuBarFragment: String?
}

/// Human-readable short phrase for a collector warning code.
func collectionWarningLabel(_ code: String) -> String {
    switch code {
    case "store_unreadable": return "store unreadable"
    case "sqlite_error": return "SQLite read error"
    case "sqlite_budget_exceeded": return "SQLite op budget exceeded"
    case "usage_rows_capped": return "usage row/group cap reached (500k rows / 20k groups)"
    case "session_days_capped": return "session day cap reached"
    case "model_buckets_folded": return "extra models folded"
    case "provider_buckets_folded": return "extra providers folded"
    case "task_buckets_folded": return "extra workloads folded"
    case "payload_truncated": return "payload truncated"
    case "missing_core_tokens": return "some rows missing token counts"
    case "missing_optional_tokens": return "optional token components unavailable"
    case "corrupt_counter": return "corrupt counter skipped"
    case "counter_saturated": return "counter saturated (64-bit limit)"
    case "invalid_timestamp": return "invalid timestamp skipped"
    default: return code.replacingOccurrences(of: "_", with: " ")
    }
}

/// Classify a record's `details.truncated`, `details.warnings`, `details.stores`,
/// and `details.saturated` into a single consistent UI/receipt/menubar summary.
func classifyCollectionWarnings(_ rec: UsageRecord?) -> CollectionWarningSummary {
    guard let details = rec?.details else {
        return CollectionWarningSummary(
            isPartialCollection: false,
            isOptionalTokensOnly: false,
            isSaturated: false,
            omissionWarnings: [],
            contextReasons: [],
            bannerText: nil,
            sectionNoticeText: nil,
            menuBarFragment: nil
        )
    }

    let saturated = isRecordSaturated(rec)
    let rawWarnings = details.warnings
    var seen = Set<String>()
    var omissionWarnings: [String] = []
    var sawOptionalMissing = false
    if let warnings = rawWarnings {
        for code in warnings {
            if code == "missing_optional_tokens" {
                sawOptionalMissing = true
                continue
            }
            if seen.insert(code).inserted {
                omissionWarnings.append(code)
            }
        }
    }

    let stores = details.stores
    let hasFailedStores = (stores?.failed ?? 0) > 0
    // Legacy collector (no `warnings` key) falls back to `details.truncated == true`.
    // Typed collector suppresses partial-collection alarms when only optional tokens are absent.
    let hasLegacyTruncation = (details.truncated == true) && (rawWarnings == nil)
    let isPartialCollection = hasFailedStores || !omissionWarnings.isEmpty || hasLegacyTruncation
    let isOptionalTokensOnly = !isPartialCollection && sawOptionalMissing

    var contextReasons: [String] = []
    if let stores = stores, stores.failed > 0 {
        if stores.found > 0 {
            let plural = stores.found == 1 ? "store" : "stores"
            contextReasons.append("\(stores.failed) of \(stores.found) \(plural) unreadable")
        } else {
            let plural = stores.failed == 1 ? "store" : "stores"
            contextReasons.append("\(stores.failed) \(plural) unreadable")
        }
    }
    for code in omissionWarnings {
        // Avoid duplicating generic "store unreadable" when exact failed store count is already shown.
        if code == "store_unreadable", hasFailedStores {
            continue
        }
        contextReasons.append(collectionWarningLabel(code))
    }

    let bannerText: String?
    let sectionNoticeText: String?
    let menuBarFragment: String?
    if isPartialCollection {
        if contextReasons.isEmpty {
            bannerText = "Partial local collection — some stores or activity may be omitted."
            sectionNoticeText = "Partial collection — some stores or activity may be omitted"
            menuBarFragment = "Partial local collection"
        } else {
            let joined = contextReasons.joined(separator: "; ")
            bannerText = "Partial local collection — some stores or activity may be omitted (\(joined))."
            sectionNoticeText = "Partial collection — \(joined)"
            menuBarFragment = "Partial local collection (\(joined))"
        }
    } else {
        bannerText = nil
        sectionNoticeText = nil
        menuBarFragment = nil
    }

    return CollectionWarningSummary(
        isPartialCollection: isPartialCollection,
        isOptionalTokensOnly: isOptionalTokensOnly,
        isSaturated: saturated,
        omissionWarnings: omissionWarnings,
        contextReasons: contextReasons,
        bannerText: bannerText,
        sectionNoticeText: sectionNoticeText,
        menuBarFragment: menuBarFragment
    )
}

/// #5.2: Concise non-blocking diagnostic text when lossy account decoding skipped
/// malformed entries so schema drift isn't silent.
func skippedAccountsDiagnosticText(_ count: Int) -> String? {
    guard count > 0 else { return nil }
    let plural = count == 1 ? "snapshot" : "snapshots"
    return "Skipped \(count) unreadable account quota \(plural) (schema mismatch)."
}

/// Blind Spot #1 + #11.3.3: Retain expired account snapshots per-provider across
/// refreshes for the SAME launch scope so expired providers stay visible with an
/// explicit expired state until fresh snapshots arrive. Unexpired accounts that
/// disappear on disk (deleted), or a launch-scope change, clear cleanly.
func mergeRetainedAccounts(previous: [AccountSnapshot]?,
                           previousScope: CollectionLaunchScope?,
                           incoming: [AccountSnapshot],
                           incomingScope: CollectionLaunchScope,
                           now: Date = Date()) -> [AccountSnapshot] {
    guard let prev = previous, !prev.isEmpty, previousScope == incomingScope else {
        return incoming
    }
    let incomingProviders = Set(incoming.map(\.provider))
    // Providers that had a fresh snapshot in `previous` and disappeared from `incoming`
    // were removed on disk rather than expiring past TTL — do not retain them.
    let previouslyFreshProviders = Set(prev.filter { isSnapshotFresh($0, now: now) }.map(\.provider))
    var retainedExpired: [AccountSnapshot] = []
    var seenRetainedProviders = Set<String>()
    for snap in prev {
        guard !incomingProviders.contains(snap.provider),
              !previouslyFreshProviders.contains(snap.provider),
              !isSnapshotFresh(snap, now: now),
              seenRetainedProviders.insert(snap.provider).inserted else {
            continue
        }
        retainedExpired.append(snap)
    }
    return incoming + retainedExpired
}

/// Order account snapshots for rendering: fresh providers first, then expired
/// providers, preserving relative order within each group (#8.9).
func orderedAccountSnapshots(_ accounts: [AccountSnapshot], now: Date = Date()) -> [AccountSnapshot] {
    let fresh = accounts.filter { isSnapshotFresh($0, now: now) }
    let expired = accounts.filter { !isSnapshotFresh($0, now: now) }
    return fresh + expired
}

// MARK: - B5: Usage receipt formatter

/// B5: Format a plain-text usage receipt for clipboard copy.
/// Includes: snapshot timestamp, intended scope, coverage qualification,
/// today's estimate, recorded-history totals, unknown values, data-source explanation.
/// Excludes: file paths, profile/account identifiers, task labels, raw stderr, session content.
/// The freshness timestamp is the SNAPSHOT time (updatedAt), never the copy time.
/// A1: `launchScope` is the app's measured launch scope — the receipt states
/// what was actually collected under, never just the producer's constant
/// intent label.
func formatUsageReceipt(_ rec: UsageRecord, loadState: UsageModel.LoadState,
                        launchScope: CollectionLaunchScope,
                        now: Date = Date()) -> String {
    var lines: [String] = []
    let warningSummary = classifyCollectionWarnings(rec)
    let isSaturated = warningSummary.isSaturated

    // Header
    lines.append("Hermes Usage Summary")
    lines.append("")

    // Snapshot timestamp (from collector, not copy time)
    if let updatedAt = rec.updatedAt {
        lines.append("Collected: \(updatedAt)")
    } else {
        lines.append("Collected: timestamp unavailable")
    }
    if let accDate = rec.accountingDate {
        lines.append("Accounting date: \(accDate)")
    }

    // Intended scope (from details or root)
    let scope = rec.details?.scope ?? "device"
    let coverage = rec.details?.coverage ?? "bounded local history"
    lines.append("Scope: \(scope) (intended, not proven complete)")
    // A1: the MEASURED launch scope — what the collector subprocess was
    // actually given — stated alongside the producer's intent label, which
    // is constant "device" regardless of inherited HERMES_HOME.
    lines.append("Collected under: \(scopeDescription(launchScope: launchScope))")
    lines.append("Coverage: \(coverage)")

    // Retained snapshot status (derived from the saved record itself when
    // copying during .loading or .stale, so refresh state never masks partial
    // coverage or claims "not yet collected" for a populated saved snapshot).
    let recordStatusLine: String = {
        if rec.hasLocalStats == false {
            return "Status: no local data found"
        }
        if warningSummary.isPartialCollection {
            if warningSummary.contextReasons.isEmpty {
                return "Status: partial collection (some stores or activity may be omitted)"
            }
            return "Status: partial collection (\(warningSummary.contextReasons.joined(separator: "; ")))"
        }
        return "Status: complete collection"
    }()

    switch loadState {
    case .success:
        lines.append(recordStatusLine)
    case .noData:
        lines.append("Status: no local data found")
    case .noStores:
        lines.append("Status: no session stores found")
    case .unreadable:
        lines.append("Status: stores exist but could not be read")
    case .unrecognized:
        lines.append("Status: data format not recognized")
    case .failed:
        lines.append("Status: collection failed")
    case .stale:
        lines.append(recordStatusLine)
        lines.append("Refresh: failed (showing previous data)")
    case .loading:
        lines.append(recordStatusLine)
        lines.append("Refresh: in progress (showing previous data)")
    case .initial:
        lines.append("Status: not yet collected")
    }

    if isSaturated {
        lines.append("Warning: \(saturationNoticeText())")
    }

    lines.append("")

    // R4 + #7 + R3 #3: Daily estimate qualified by accounting date and partial token flag
    let snapshotDayLabel = recordAccountingDate(rec).map { formatSnapshotDay($0, now: now) } ?? "snapshot day"
    if let todayTokens = rec.todayTotalTokens {
        if rec.todayTokensPartial == true {
            lines.append("Daily estimate (\(snapshotDayLabel)): at least \(exactTokens(todayTokens)) (estimated; some token counts unavailable)")
        } else {
            lines.append("Daily estimate (\(snapshotDayLabel)): \(exactTokens(todayTokens)) (estimated)")
        }
    } else if isSaturated {
        lines.append("Daily estimate (\(snapshotDayLabel)): unavailable (counter saturated — exceeded 64-bit limit)")
    } else {
        lines.append("Daily estimate (\(snapshotDayLabel)): unavailable")
    }

    // Recorded history totals
    if let totals = rec.details?.totals {
        if let tokens = totals.tokens {
            let recordedPartial = (totals.partialTokens == true)
                || (totals.partialTokens == nil
                    && rec.modelUsage?.values.contains(where: { $0.hasPartialCoreComponent }) == true)
            if recordedPartial {
                lines.append("Recorded history: at least \(exactTokens(tokens)) (some token counts unavailable)")
            } else {
                lines.append("Recorded history: \(exactTokens(tokens))")
            }
        } else if isSaturated {
            lines.append("Recorded history: unavailable (counter saturated — exceeded 64-bit limit)")
        } else {
            lines.append("Recorded history: unavailable")
        }

        if let calls = totals.calls {
            let unknownText: String
            if let unknown = totals.unknownCallRows, unknown > 0 {
                let plural = unknown == 1 ? "row" : "rows"
                unknownText = " (call count unavailable for \(unknown) \(plural))"
            } else {
                unknownText = ""
            }
            lines.append("Reported calls: \(calls)\(unknownText)")
        } else if let unknown = totals.unknownCallRows, unknown > 0 {
            let plural = unknown == 1 ? "row" : "rows"
            lines.append("Reported calls: unavailable (call count unavailable for \(unknown) \(plural))")
        } else {
            lines.append("Reported calls: unavailable")
        }

        if let estUsd = totals.estimatedUsd {
            // t_86335d26: mirror the totals chip when the unknown-cost gate
            // fires — same gate (hasUnknownCostContributor), same "≥" number
            // (totalsCostChipText), same known-providers wording — so the
            // copied receipt and the on-screen chip can never disagree when
            // produced from one record. Unqualified receipts stay
            // byte-identical; the recorded number itself is never altered,
            // only qualified.
            if hasUnknownCostContributor(rec) {
                lines.append("Estimated cost: \(totalsCostChipText(rec)) (sum of known providers; \(unknownCostContributorPhrase(rec)) — total may be higher; not invoice reconciliation)")
            } else {
                lines.append("Estimated cost: \(compactCost(estUsd)) (not invoice reconciliation)")
            }
        } else {
            lines.append("Estimated cost: unavailable")
        }

        if let actualUsd = totals.actualUsd {
            lines.append("Actual cost: \(compactCost(actualUsd)) (database observation)")
        }

        if let reasoning = aggregateReasoning(rec) {
            lines.append("Total reasoning: \(exactTokens(reasoning)) (aggregate)")
        }

        if let cache = aggregateCacheSummary(rec) {
            lines.append("Cache: \(cache.help)")
        }
    } else {
        let fallbackTokens = totalsTokensDisplay(rec)
        if fallbackTokens.value != "—" {
            if fallbackTokens.isPartial {
                let lowered = fallbackTokens.help.prefix(1).lowercased() + fallbackTokens.help.dropFirst()
                lines.append("Recorded history: \(lowered)")
            } else {
                lines.append("Recorded history: \(fallbackTokens.help)")
            }
        } else if fallbackTokens.help.contains("exceeds display limit") {
            lines.append("Recorded history: unavailable (count exceeds display limit)")
        } else if isSaturated {
            lines.append("Recorded history: unavailable (counter saturated — exceeded 64-bit limit)")
        } else {
            lines.append("Recorded history: unavailable")
        }
        lines.append("Reported calls: unavailable")
        lines.append("Estimated cost: unavailable")
    }

    if let sub = aggregateSubscriptionSplit(rec) {
        lines.append("Subscription tokens: \(sub.help)")
    }

    if let activity = historyActivitySummary(rec) {
        lines.append("Activity: \(activity.text)")
    }

    lines.append("")

    // Provider summary (aggregate only, no identifiers)
    if let providers = rec.providerUsage, !providers.isEmpty {
        let count = providers.count
        let plural = count == 1 ? "provider" : "providers"
        lines.append("Providers: \(count) \(plural)")
    }

    // Model summary (aggregate only)
    if let models = rec.modelUsage, !models.isEmpty {
        let count = models.count
        let plural = count == 1 ? "model" : "models"
        lines.append("Models: \(count) \(plural)")
    }

    lines.append("")

    // Data source explanation
    if let attribution = rec.details?.dailyAttribution {
        lines.append("Daily attribution: \(attribution)")
    }
    lines.append("Source: local Hermes Agent session stores on this Mac")
    lines.append("App version: \(appVersionDescription())")
    lines.append("")
    lines.append("This is bounded local history, not a complete inventory.")
    lines.append("Costs are database observations, not billing statements.")

    return lines.joined(separator: "\n")
}

/// t_b2280a32: the app's own version identity, read from the bundle's
/// Info.plist (the same fields Finder's Get Info reports). Published builds
/// are stamped at release time (CFBundleShortVersionString = the tag,
/// CFBundleVersion = the CI build iteration); untagged builds declare
/// 0.0.0 with a derived build number. Surfaced in the copied receipt so
/// "which build is running?" is answerable without hashing the executable.
/// Failure to read the plist is stated honestly, never defaulted.
///
/// t_c9ec490a: this type is the single source of version identity for the
/// receipt, the post-copy AX announcement, AND the More → About panel.
/// The bundle plist is read exactly once, in `current`; every string the
/// panel renders derives from that one read. The panel never re-reads
/// Info.plist and never invents a value: a failed read renders
/// "version unavailable" in every field, never an empty string.
struct AppVersion: Equatable {
    /// nil when the plist is unreadable or the key is missing/empty.
    let shortVersion: String?
    let build: String?
    /// Explicit release-channel metadata (`HermesUsageReleaseChannel`). Only
    /// published tag builds set "release"; local/probe builds leave this nil.
    let releaseChannel: String?

    /// The ONE read of Bundle.main.infoDictionary (static let = read once).
    static let current = AppVersion(infoDictionary: Bundle.main.infoDictionary)

    /// Injectable init — tests drive the release / versioned-local /
    /// untagged-dev / plist-failure paths without touching Bundle.main.
    init(infoDictionary: [String: Any]?) {
        let short = infoDictionary?["CFBundleShortVersionString"] as? String
        let build = infoDictionary?["CFBundleVersion"] as? String
        let channel = infoDictionary?["HermesUsageReleaseChannel"] as? String
        self.shortVersion = (short?.isEmpty == false) ? short : nil
        self.build = (build?.isEmpty == false) ? build : nil
        self.releaseChannel = (channel?.isEmpty == false) ? channel : nil
    }

    /// Parity with t_b2280a32's single guard: identity is available only
    /// when BOTH plist fields were read non-empty.
    var isAvailable: Bool { shortVersion != nil && build != nil }

    /// Untagged builds are stamped 0.0.0 by build.sh by design (no tag
    /// exists), so 0.0.0 IS the dev-build signal.
    var isDevBuild: Bool { shortVersion == "0.0.0" }

    /// True only when the bundle carries explicit published release metadata
    /// alongside a non-dev marketing version.
    var isPublishedRelease: Bool {
        isAvailable && !isDevBuild && releaseChannel == "release"
    }

    /// One-line identity used by the copied receipt and the post-copy AX
    /// announcement. Byte-identical to t_b2280a32's rendered contract.
    var description: String {
        guard let short = shortVersion, let build = build else {
            return "version unavailable"
        }
        return "\(short) (build \(build))"
    }

    // t_c9ec490a: per-field strings for the About panel. Each is honest
    // on the failure path — "version unavailable", never empty.
    var shortVersionDisplay: String { shortVersion ?? "version unavailable" }
    var buildDisplay: String { build ?? "version unavailable" }
    /// Distinguishes published releases, local/probe versioned builds, and untagged dev builds.
    var statusDisplay: String {
        guard isAvailable else { return "version unavailable" }
        if isDevBuild { return "Development build (untagged)" }
        return isPublishedRelease ? "Release" : "Versioned build"
    }
}

func appVersionDescription() -> String { AppVersion.current.description }

/// Structured workload/task row carrying partial-token, unknown-call, actual-cost,
/// and row-status metadata.
struct WorkloadEntry: Equatable {
    let name: String
    let tokens: Int?
    let partialTokens: Bool
    let calls: Int?
    let unknownCallRows: Int
    let estimatedUsd: Double?
    let actualUsd: Double?
    let latestStatusRows: [String: Int]?

    var unknownCostRows: Int {
        latestStatusRows?["unknown"] ?? 0
    }

    init(name: String,
         tokens: Int?,
         partialTokens: Bool,
         calls: Int?,
         unknownCallRows: Int,
         estimatedUsd: Double?,
         actualUsd: Double? = nil,
         latestStatusRows: [String: Int]? = nil) {
        self.name = name
        self.tokens = tokens
        self.partialTokens = partialTokens
        self.calls = calls
        self.unknownCallRows = unknownCallRows
        self.estimatedUsd = estimatedUsd
        self.actualUsd = actualUsd
        self.latestStatusRows = latestStatusRows
    }
}

/// Sort tasks by priority (explicit before ordinary/unknown/other), then
/// observed tokens before nil tokens, then tokens descending, then key ascending.
func sortedTaskEntries(_ rec: UsageRecord) -> [WorkloadEntry] {
    guard let tasks = rec.details?.tasks else { return [] }
    let sorted = tasks.sorted { lhs, rhs in
        let lhsPriority = taskSortPriority(lhs.key)
        let rhsPriority = taskSortPriority(rhs.key)
        if lhsPriority != rhsPriority {
            return lhsPriority < rhsPriority
        }
        let lhsHas = lhs.value.tokens != nil
        let rhsHas = rhs.value.tokens != nil
        if lhsHas != rhsHas {
            return lhsHas
        }
        let lhsTokens = lhs.value.tokens ?? 0
        let rhsTokens = rhs.value.tokens ?? 0
        if lhsTokens != rhsTokens {
            return lhsTokens > rhsTokens
        }
        return lhs.key < rhs.key
    }
    return sorted.map {
        WorkloadEntry(
            name: $0.key,
            tokens: $0.value.tokens,
            partialTokens: $0.value.partialTokens == true,
            calls: $0.value.calls,
            unknownCallRows: $0.value.unknownCallRows ?? 0,
            estimatedUsd: $0.value.estimatedUsd,
            actualUsd: $0.value.actualUsd,
            latestStatusRows: $0.value.latestStatusRows
        )
    }
}

/// Display helper for a workload row's USD column, consistent with `providerCostDisplay`
/// (surfaces `actualUsd` when present and qualifies with `≥` when `latestStatusRows["unknown"] > 0`).
func workloadCostDisplay(_ task: WorkloadEntry) -> (value: String, sublabel: String?, help: String) {
    providerCostDisplay(
        estimatedUsd: task.estimatedUsd,
        actualUsd: task.actualUsd,
        unknownCostRows: task.unknownCostRows
    )
}

/// Display helper for a workload row's token column (honors partialTokens with floor + ≥,
/// and surfaces 64-bit counter saturation on nil tokens).
func workloadTokensDisplay(tokens: Int?, partialTokens: Bool, saturated: Bool = false) -> (value: String, help: String) {
    if let t = tokens {
        if partialTokens {
            return ("≥ \(compactTokensFloor(t))", "At least \(exactTokens(t)) (some token counts unavailable)")
        }
        return (compactTokens(Double(t)), exactTokens(t))
    }
    return ("—", nilTokenHelpText(saturated: saturated))
}

/// Display helper for a workload row's calls column (exposes exact count + unknownCallRows in help).
func workloadCallsDisplay(calls: Int?, unknownCallRows: Int) -> (value: String, help: String) {
    if let c = calls {
        let base = "\(tokenCountString(c)) reported \(c == 1 ? "call" : "calls")"
        if unknownCallRows > 0 {
            let plural = unknownCallRows == 1 ? "row" : "rows"
            return (compactTokens(Double(c)), "\(base); call count unavailable for \(unknownCallRows) usage \(plural)")
        }
        return (compactTokens(Double(c)), base)
    }
    if unknownCallRows > 0 {
        let plural = unknownCallRows == 1 ? "row" : "rows"
        return ("—", "Calls unavailable; call count unavailable for \(unknownCallRows) usage \(plural)")
    }
    return ("—", "Calls not recorded")
}

/// F3: Format explicit accessibility summary for a workload row.
/// Names unavailable, partial, and saturated values rather than relying on punctuation or inherited help.
func formatWorkloadAccessibilitySummary(_ task: WorkloadEntry, saturated: Bool = false) -> String {
    var parts: [String] = [taskLabel(task.name)]

    if let calls = task.calls {
        let callWord = calls == 1 ? "call" : "calls"
        if task.unknownCallRows > 0 {
            let plural = task.unknownCallRows == 1 ? "row" : "rows"
            parts.append("\(calls) \(callWord); call count unavailable for \(task.unknownCallRows) usage \(plural)")
        } else {
            parts.append("\(calls) \(callWord)")
        }
    } else if task.unknownCallRows > 0 {
        let plural = task.unknownCallRows == 1 ? "row" : "rows"
        parts.append("Calls not recorded; call count unavailable for \(task.unknownCallRows) usage \(plural)")
    } else {
        parts.append("Calls not recorded")
    }

    if let tokens = task.tokens {
        // A8: exact, not compact — this summary is the exact-value access
        // for the workload row's compact token figure (±500 in 10k–999,999).
        if task.partialTokens {
            parts.append("at least \(exactTokens(tokens)) (some token counts unavailable)")
        } else {
            parts.append("\(exactTokens(tokens))")
        }
    } else if saturated {
        parts.append("Token count exceeded 64-bit limit (counter saturated)")
    } else {
        parts.append("Tokens not recorded")
    }

    if task.unknownCostRows > 0 {
        let suffix = " (\(unknownCostRowsDescription(task.unknownCostRows)))"
        if let actual = task.actualUsd, let estimated = task.estimatedUsd {
            parts.append("Actual cost at least \(compactCostFloor(actual)), Estimated cost at least \(compactCostFloor(estimated))\(suffix)")
        } else if let actual = task.actualUsd {
            parts.append("Actual cost at least \(compactCostFloor(actual))\(suffix)")
        } else if let usd = task.estimatedUsd {
            parts.append("Cost at least \(compactCostFloor(usd))\(suffix)")
        } else {
            parts.append("Cost unavailable; not zero")
        }
    } else if let actual = task.actualUsd, let estimated = task.estimatedUsd {
        parts.append("Actual cost \(compactCost(actual)), Estimated cost \(compactCost(estimated))")
    } else if let actual = task.actualUsd {
        parts.append("Actual cost \(compactCost(actual))")
    } else if let usd = task.estimatedUsd {
        parts.append("Cost \(compactCost(usd))")
    } else {
        parts.append("Cost unavailable; not zero")
    }

    return parts.joined(separator: ", ")
}

/// Backwards-compatible tuple overload for formatWorkloadAccessibilitySummary.
func formatWorkloadAccessibilitySummary(_ task: (name: String, tokens: Int?, calls: Int?, estimatedUsd: Double?)) -> String {
    formatWorkloadAccessibilitySummary(WorkloadEntry(
        name: task.name,
        tokens: task.tokens,
        partialTokens: false,
        calls: task.calls,
        unknownCallRows: 0,
        estimatedUsd: task.estimatedUsd
    ))
}

/// Format display label for a provider name (shared by visual rows and AX).
func providerDisplayLabel(_ p: String) -> String {
    switch p {
    case "openai-codex": return "Codex"
    case "anthropic": return "Anthropic"
    case "nous": return "Nous"
    case "deepseek": return "DeepSeek"
    case "zai": return "Zhipu"
    case "meta-ai": return "Meta"
    case "xai": return "xAI"
    case "openrouter": return "OpenRouter"
    case "cerebras": return "Cerebras"
    default: return p
    }
}

/// Per-provider cost breakdown preserving estimated USD, actual USD, and
/// unknown-cost row counts as separate facts (#6.12 / #5.8).
struct ProviderCostBreakdown: Equatable {
    let estimatedUsd: Double?
    let actualUsd: Double?
    let unknownCostRows: Int

    init(estimatedUsd: Double?, actualUsd: Double?, unknownCostRows: Int = 0) {
        self.estimatedUsd = estimatedUsd
        self.actualUsd = actualUsd
        self.unknownCostRows = unknownCostRows
    }
}

/// Display helper for a provider or workload row's USD column (#6.12 / #5.8).
/// Prefers `actualUsd` when present (with `"actual"` sublabel), keeps estimated
/// & actual as separate facts (never summed) in `.help`, and qualifies sums with
/// downward-floored `"≥ $X"` when `unknownCostRows > 0`.
func providerCostDisplay(estimatedUsd: Double?,
                         actualUsd: Double?,
                         unknownCostRows: Int = 0) -> (value: String, sublabel: String?, help: String) {
    let hasUnknown = unknownCostRows > 0
    if let actual = actualUsd, let estimated = estimatedUsd {
        if hasUnknown {
            let unknownDesc = unknownCostRowsDescription(unknownCostRows)
            return (
                "≥ \(compactCostFloor(actual))",
                "actual",
                "Recorded actual: at least \(compactCostFloor(actual)); recorded estimate: at least \(compactCostFloor(estimated)) (\(unknownDesc) — total may be higher; separate facts — do not sum; not invoice reconciliation)"
            )
        }
        return (
            compactCost(actual),
            "actual",
            "Recorded actual: \(compactCost(actual)); recorded estimate: \(compactCost(estimated)) (separate facts — do not sum; not invoice reconciliation)"
        )
    }
    if let actual = actualUsd {
        if hasUnknown {
            let unknownDesc = unknownCostRowsDescription(unknownCostRows)
            return (
                "≥ \(compactCostFloor(actual))",
                "actual",
                "Recorded actual: at least \(compactCostFloor(actual)) (\(unknownDesc) — total may be higher; database observation; not invoice reconciliation)"
            )
        }
        return (
            compactCost(actual),
            "actual",
            "Recorded actual: \(compactCost(actual)) (database observation; not invoice reconciliation)"
        )
    }
    if let estimated = estimatedUsd {
        if hasUnknown {
            let unknownDesc = unknownCostRowsDescription(unknownCostRows)
            return (
                "≥ \(compactCostFloor(estimated))",
                nil,
                "Recorded estimate: at least \(compactCostFloor(estimated)) (\(unknownDesc) — total may be higher)"
            )
        }
        return (
            compactCost(estimated),
            nil,
            "Recorded estimate: \(compactCost(estimated)); costs may be unreported by some providers"
        )
    }
    return ("—", nil, "Cost unavailable; not zero — no estimate reported")
}

/// Exact-value accessibility summary for a provider row (A8 / F3 / #6.12 / #5.3 parity).
func formatProviderAccessibilitySummary(providerName: String,
                                        usage: ProviderUsage,
                                        costUsd: Double?,
                                        actualUsd: Double? = nil,
                                        unknownCostRows: Int = 0,
                                        saturated: Bool = false) -> String {
    var parts: [String] = [providerDisplayLabel(providerName)]
    if let t = usage.tokens {
        if usage.tokensPartial == true {
            parts.append("at least \(exactTokens(t)) (some token counts unavailable)")
        } else {
            parts.append(exactTokens(t))
        }
    } else {
        parts.append(nilTokenHelpText(saturated: saturated))
    }
    if unknownCostRows > 0 {
        let suffix = " (\(unknownCostRowsDescription(unknownCostRows)))"
        if let actual = actualUsd, let estimated = costUsd {
            parts.append("Actual cost at least \(compactCostFloor(actual)), Estimated cost at least \(compactCostFloor(estimated))\(suffix)")
        } else if let actual = actualUsd {
            parts.append("Actual cost at least \(compactCostFloor(actual))\(suffix)")
        } else if let usd = costUsd {
            parts.append("Cost at least \(compactCostFloor(usd))\(suffix)")
        } else {
            parts.append("Cost unavailable; not zero")
        }
    } else if let actual = actualUsd, let estimated = costUsd {
        parts.append("Actual cost \(compactCost(actual)), Estimated cost \(compactCost(estimated))")
    } else if let actual = actualUsd {
        parts.append("Actual cost \(compactCost(actual))")
    } else if let usd = costUsd {
        parts.append("Cost \(compactCost(usd))")
    } else {
        parts.append("Cost unavailable; not zero")
    }
    if let sub = providerSubscriptionDisplay(usage) {
        parts.append(sub.accessibilitySuffix)
    }
    return parts.joined(separator: ", ")
}

/// Short display name for a model identifier ("deepseek/deepseek-v4-flash" -> "deepseek-v4-flash").
func shortModelName(_ model: String) -> String {
    if let slash = model.firstIndex(of: "/") {
        return String(model[model.index(after: slash)...])
    }
    return model
}

/// #5.17: Disambiguate colliding `shortModelName` labels across displayed model IDs.
/// When two or more distinct model IDs share the same suffix after `/` (e.g.
/// `anthropic/claude-sonnet-4` and `openrouter/claude-sonnet-4`), preserves the
/// full provider-prefixed ID for colliding entries while keeping short names for
/// unique ones.
func disambiguatedModelNames(_ modelIDs: [String]) -> [String: String] {
    let uniqueIDs = Set(modelIDs)
    var counts: [String: Int] = [:]
    for id in uniqueIDs {
        counts[shortModelName(id), default: 0] += 1
    }
    var result: [String: String] = [:]
    for id in uniqueIDs {
        let short = shortModelName(id)
        result[id] = (counts[short] ?? 0) > 1 ? id : short
    }
    return result
}

/// #5.17: Sort providers with observed tokens before nil tokens (matching
/// `sortedModelEntries` and `sortedTaskEntries`), then tokens descending,
/// then provider key ascending.
func sortedProviderEntries(_ rec: UsageRecord) -> [(String, ProviderUsage)] {
    guard let p = rec.providerUsage else { return [] }
    return p.map { ($0.key, $0.value) }.sorted { lhs, rhs in
        let lHas = lhs.1.tokens != nil
        let rHas = rhs.1.tokens != nil
        if lHas != rHas { return lHas }
        let lTokens = lhs.1.tokens ?? 0
        let rTokens = rhs.1.tokens ?? 0
        if lTokens != rTokens { return lTokens > rTokens }
        return lhs.0 < rhs.0
    }
}

/// #5.17: Collapsed models toggle label with hidden-models token subtotal,
/// exact-count tooltip, and VoiceOver AX label (A8).
func collapsedModelsToggleDisplay(allRows: [(String, Int?)],
                                  modelUsage: [String: ModelUsage]?,
                                  visibleLimit: Int = 8,
                                  saturated: Bool = false) -> (label: String, help: String, accessibilityLabel: String)? {
    guard allRows.count > visibleLimit else { return nil }
    let hiddenRows = allRows.dropFirst(visibleLimit)
    let totalCount = allRows.count
    let hiddenCount = hiddenRows.count
    let hiddenWord = hiddenCount == 1 ? "model" : "models"

    var sum = 0
    var hasAnyObserved = false
    var hasPartial = false
    var hasUnobserved = false
    var overflowed = false

    for (name, total) in hiddenRows {
        let mu = modelUsage?[name]
        if mu?.didTotalOverflow == true {
            overflowed = true
            break
        }
        if let t = total {
            let (next, ov) = sum.addingReportingOverflow(t)
            if ov {
                overflowed = true
                break
            }
            sum = next
            hasAnyObserved = true
            if mu?.isPartiallyObserved == true {
                hasPartial = true
            }
        } else {
            hasUnobserved = true
        }
    }

    if overflowed {
        return (
            label: "Show all models (\(totalCount)) · — hidden",
            help: "Show \(hiddenCount) more \(hiddenWord) (hidden token subtotal exceeds display limit)",
            accessibilityLabel: "Show all \(totalCount) models, \(hiddenCount) hidden, hidden token subtotal unavailable"
        )
    }
    if !hasAnyObserved {
        let reason = nilTokenHelpText(saturated: saturated)
        return (
            label: "Show all models (\(totalCount)) · — hidden",
            help: "Show \(hiddenCount) more \(hiddenWord) (\(reason))",
            accessibilityLabel: "Show all \(totalCount) models, \(hiddenCount) hidden, \(reason)"
        )
    }
    if hasPartial || hasUnobserved {
        let compact = "≥ \(compactTokensFloor(sum))"
        return (
            label: "Show all models (\(totalCount)) · \(compact) hidden",
            help: "Show \(hiddenCount) more \(hiddenWord) totaling at least \(exactTokens(sum)) (some token counts unavailable)",
            accessibilityLabel: "Show all \(totalCount) models, \(hiddenCount) hidden totaling at least \(exactTokens(sum))"
        )
    }
    let compact = compactTokens(Double(sum))
    return (
        label: "Show all models (\(totalCount)) · \(compact) hidden",
        help: "Show \(hiddenCount) more \(hiddenWord) totaling \(exactTokens(sum))",
        accessibilityLabel: "Show all \(totalCount) models, \(hiddenCount) hidden totaling \(exactTokens(sum))"
    )
}

/// Sort today's per-model entries by tokens descending, pinning collector's "other" bucket last.
func sortedTodayModelEntries(_ rec: UsageRecord) -> [(key: String, tokens: Int)] {
    guard let byModel = rec.todayTokensByModel else { return [] }
    return byModel.sorted { lhs, rhs in
        let lOther = lhs.key == "other"
        let rOther = rhs.key == "other"
        if lOther != rOther { return !lOther }
        if lhs.value != rhs.value { return lhs.value > rhs.value }
        return lhs.key < rhs.key
    }.map { (key: $0.key, tokens: $0.value) }
}

/// Display label for a model in todayTokensByModel ("other" -> "Other models", else shortModelName).
func todayModelDisplayLabel(_ key: String) -> String {
    key == "other" ? "Other models" : shortModelName(key)
}

/// Display helper for a todayTokensByModel entry; honors todayTokensPartial with floor + ≥.
func todayModelTokensDisplay(tokens: Int, isPartial: Bool) -> (value: String, help: String) {
    if isPartial {
        return ("≥ \(compactTokensFloor(tokens))", "At least \(exactTokens(tokens)) (some token counts unavailable)")
    }
    return (compactTokens(Double(tokens)), exactTokens(tokens))
}

/// F5: Check if any workload row has a genuinely unavailable cost (neither
/// estimated nor actual USD observed, and not exclusively subscription-included).
func hasNilWorkloadCost(_ rec: UsageRecord) -> Bool {
    guard let tasks = rec.details?.tasks else { return false }
    return tasks.values.contains { task in
        if task.estimatedUsd != nil || task.actualUsd != nil {
            return false
        }
        let included = task.latestStatusRows?["included"] ?? 0
        let unknown = task.latestStatusRows?["unknown"] ?? 0
        if included > 0 && unknown == 0 {
            return false
        }
        return true
    }
}

/// F6: Format call-coverage warning for the summary.
/// Uses the same phrasing as formatCallAvailability for consistency.
func formatCallCoverageWarning(unknownCallRows: Int) -> String {
    let plural = unknownCallRows == 1 ? "row" : "rows"
    return "Call count unavailable for \(unknownCallRows) usage \(plural)"
}

// MARK: - A1: Measured collection scope (accuracy audit t_d11f2784)

/// A1: The launch scope the app ACTUALLY gave the collector. "Measured" in
/// the minimal sense the app can guarantee: the collector subprocess is
/// launched with a controlled environment (see PythonCollectorExecutor), so
/// discovery ran either beneath the app-selected default root or beneath an
/// inherited HERMES_HOME the app did not choose. What the audit forbade is
/// asserting "All profiles" while an inherited HERMES_HOME quietly narrows
/// the tree — this enum makes that condition a first-class, testable state.
enum CollectionLaunchScope: Equatable {
    /// Collector ran beneath the app-selected default root (~/.hermes when
    /// the app itself is launched without HERMES_HOME). This is the scope
    /// "This Mac · All profiles" truthfully describes.
    case appDefaultRoot
    /// Collector inherited a HERMES_HOME the app did not set — coverage is
    /// bounded by that environment, which the label must disclose.
    case inheritedHermesHome
}

/// A1: The single scope description rendered in the panel header, menu-bar
/// help, and receipts. Derived from the launch scope, never asserted from
/// the collector's own constant `scope: device` intent field — that field
/// says "device" for a profile-only run (see audit A1 / skill: collector
/// diagnostics). Note that even appDefaultRoot is bounded discovery under
/// one Hermes home for this user — the receipt keeps that qualifier.
func scopeDescription(launchScope: CollectionLaunchScope) -> String {
    switch launchScope {
    case .appDefaultRoot:
        return "This Mac · All profiles"
    case .inheritedHermesHome:
        return "This Mac · inherited Hermes home (may not cover all profiles)"
    }
}

/// A1 residual (t_ee403c54): store paths listed in the empty-state
/// disclosure, derived from the MEASURED launch scope. Under the app's
/// default root the conventional ~/.hermes paths are the truth; under an
/// inherited HERMES_HOME they are NOT — the collection is bounded by that
/// environment, so naming ~/.hermes/... as the source would mislead.
/// Tests drive this helper directly (same pattern as modelRowTotalText).
func emptySectionStorePaths(launchScope: CollectionLaunchScope) -> [String] {
    switch launchScope {
    case .appDefaultRoot:
        return ["~/.hermes/state.db", "~/.hermes/profiles/*/state.db"]
    case .inheritedHermesHome:
        return ["state.db stores under the inherited HERMES_HOME"]
    }
}

/// A1 residual (t_ee403c54): the empty-state scope caveat. Previously a
/// hardcoded "Scope: this device, all profiles" string that rendered in the
/// .noData and quota-only states — which an inherited-HERMES_HOME run also
/// reaches — asserting "all profiles" while coverage was bounded to the
/// inherited home. Now composed from the same scopeDescription every other
/// surface uses, so the empty state cannot disagree with the header.
func emptySectionScopeCaveat(launchScope: CollectionLaunchScope) -> String {
    "Scope: \(scopeDescription(launchScope: launchScope)) · reads local databases read-only; "
        + "never creates missing store files"
}

/// Resolve effective HERMES_HOME directory matching collector semantics:
/// `os.environ.get("HERMES_HOME") or "~/.hermes"`.
func effectiveHermesHome(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
    if let raw = environment["HERMES_HOME"], !raw.isEmpty {
        let expanded = (raw as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes", isDirectory: true)
}

/// Strictly local SQLite checkpoint database path used by the collector to track
/// per-day counter deltas for multi-day sessions without network or credentials.
func defaultCheckpointDBURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
    homeDirectory
        .appendingPathComponent("Library/Application Support/ca.andrehugo.hermes-usage", isDirectory: true)
        .appendingPathComponent("delta-checkpoints.sqlite3", isDirectory: false)
}

/// Concise human-readable presentation of `details.dailyAttribution` surfaced in
/// the popover Today/7d section to distinguish exact local delta checkpoints
/// from message-weighted or wall-clock span estimates.
struct DailyAttributionPresentation: Equatable {
    let subtitle: String
    let help: String
    let isExactCheckpoints: Bool
}

func dailyAttributionPresentation(_ raw: String?) -> DailyAttributionPresentation? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let lower = trimmed.lowercased()
    if lower.hasPrefix("skipped") {
        return nil
    }
    if lower == "local_delta_checkpoints"
        || (lower.contains("local_delta_checkpoints") && !lower.contains("fallback")) {
        return DailyAttributionPresentation(
            subtitle: "Daily split: exact local delta checkpoints",
            help: "Multi-day sessions are attributed using exact local delta checkpoints recorded on this Mac.",
            isExactCheckpoints: true
        )
    }
    if lower == "local_delta_checkpoints_with_fallback"
        || ((lower.contains("delta") || lower.contains("checkpoint"))
            && (lower.contains("fallback") || lower.contains("estimate") || lower.contains("mixed"))) {
        return DailyAttributionPresentation(
            subtitle: "Daily split: local checkpoints + estimates",
            help: "Observed intervals use exact local delta checkpoints; offline or pre-checkpoint gaps fall back to message-activity or span estimates.",
            isExactCheckpoints: false
        )
    }
    if lower == "message_weights" || lower.contains("assistant-message") || lower.contains("message_weight") {
        return DailyAttributionPresentation(
            subtitle: "Daily split: estimated from message activity",
            help: "Multi-day sessions are attributed from local assistant-message activity or row timestamps.",
            isExactCheckpoints: false
        )
    }
    if lower == "uniform_span" || lower.contains("uniform") || lower.contains("span") {
        return DailyAttributionPresentation(
            subtitle: "Daily split: estimated across session span",
            help: "Multi-day sessions are apportioned across their active local wall-clock span.",
            isExactCheckpoints: false
        )
    }
    return DailyAttributionPresentation(
        subtitle: "Daily split: \(trimmed)",
        help: "Daily attribution: \(trimmed)",
        isExactCheckpoints: false
    )
}

/// Header title for the Today section, reflecting exact local delta checkpoints
/// when available instead of unconditionally calling today's count estimated.
func todaySectionHeader(dayLabel: String, attribution: DailyAttributionPresentation?) -> String {
    if attribution?.isExactCheckpoints == true {
        return "\(dayLabel.capitalized) — local tokens"
    }
    return "\(dayLabel.capitalized) — estimated tokens"
}

/// Concise stale-day suffix for the narrow menu bar item when displaying a
/// prior day's token total (e.g. "yest", "3d ago", "stale").
func staleDayMenuBarCue(snapshotDay: Date?, now: Date = Date()) -> String {
    guard let snapshotDay else { return "stale" }
    let cal = Calendar.current
    let days = cal.dateComponents([.day], from: cal.startOfDay(for: snapshotDay), to: cal.startOfDay(for: now)).day ?? 1
    if days == 1 { return "yest" }
    if days > 1 { return "\(days)d ago" }
    return "stale"
}

/// A1 + #15: Capture the launch scope BEFORE any refresh. Matches the
/// collector's `os.environ.get("HERMES_HOME") or "~/.hermes"` semantics:
/// absent OR empty HERMES_HOME uses the default root; any nonempty string
/// (without trimming) is an inherited override.
func captureLaunchScope(environment: [String: String] = ProcessInfo.processInfo.environment) -> CollectionLaunchScope {
    if let home = environment["HERMES_HOME"], !home.isEmpty {
        return .inheritedHermesHome
    }
    return .appDefaultRoot
}


/// Resolve the display cost for a provider row (R3).
/// When detail data exists: normalize its keys to match providerUsage keys,
/// then look up. A miss with details present means cost was never observed → nil.
/// When detail data is absent entirely: fall back to legacy providerUsage field
/// (the only source available in old collector payloads).
///
/// A6 (accuracy audit t_d11f2784): detail keys keep up to 64 characters while
/// providerUsage keys keep 32, so distinct detail buckets can normalize onto
/// one displayed provider. Upstream accumulates each bucket's estimatedUsd
/// additively over its rows (hermes-usage.py add_detail: `bucket[key] = min(1e12,
/// (bucket[key] or 0) + value)`), so buckets sharing a normalized key are
/// DISJOINT PARTIAL SUMS of the merged provider's cost — not duplicate
/// observations. Colliding buckets must therefore SUM (regression case:
/// 0.01 + 0.01 → $0.02, previously undercounted as $0.01). A nil constituent
/// still makes the merged cost unknown: the unobserved part is positive-
/// unknown, so any specific sum would understate it.
private func resolveProviderDetailUsd(rec: UsageRecord,
                                      providerName: String,
                                      legacyValue: Double?,
                                      extract: (ProviderDetail) -> Double?) -> Double? {
    guard let providers = rec.details?.providers else {
        // No detail data at all — legacy field is the only source.
        return legacyValue
    }
    // Current canonical producer records share one unified key space across
    // providerUsage and details.providers — use exact lookup without re-folding.
    if rec.details?.providerKeySpace == "canonical" {
        return providers[providerName].flatMap(extract)
    }
    // Legacy compatibility: normalize detail keys to match providerUsage keys,
    // summing colliding buckets in deterministic sorted-key order.
    var normalized: [String: Double?] = [:]
    for key in providers.keys.sorted() {
        let mapped = cleanProvider(key)
        let value = extract(providers[key]!)
        if let existing = normalized[mapped] {
            guard let existingCost = existing, let valueCost = value else {
                normalized[mapped] = .some(nil)
                continue
            }
            normalized[mapped] = min(1e12, existingCost + valueCost)
        } else {
            normalized[mapped] = value
        }
    }
    // Detail data exists: a miss means cost was never observed → nil (em-dash).
    // Do NOT fall back to legacy zero — that would mask an unobserved cost.
    return normalized[providerName] ?? nil
}

func resolveProviderCost(rec: UsageRecord, providerName: String, legacyCost: Double?) -> Double? {
    resolveProviderDetailUsd(rec: rec, providerName: providerName, legacyValue: legacyCost, extract: { $0.estimatedUsd })
}

/// Resolve per-provider actual USD cost (#6.12 / #5.8), mirroring `resolveProviderCost`'s
/// canonical exact lookup and deterministic legacy collision fold.
func resolveProviderActualCost(rec: UsageRecord, providerName: String, legacyActualCost: Double?) -> Double? {
    resolveProviderDetailUsd(rec: rec, providerName: providerName, legacyValue: legacyActualCost, extract: { $0.actualUsd })
}

/// Resolve per-provider unknown-cost row counts from `details.providers`,
/// matching `resolveProviderCost`'s canonical exact lookup and legacy fold.
func resolveProviderUnknownCostRows(rec: UsageRecord, providerName: String) -> Int {
    guard let providers = rec.details?.providers else { return 0 }
    if rec.details?.providerKeySpace == "canonical" {
        return providers[providerName]?.latestStatusRows?["unknown"] ?? 0
    }
    return providers.keys.sorted().reduce(0) { acc, key in
        guard cleanProvider(key) == providerName else { return acc }
        return acc + (providers[key]?.latestStatusRows?["unknown"] ?? 0)
    }
}

/// Resolve estimated USD, actual USD, and unknown-cost row counts for a provider row without summing them (#6.12 / #5.8).
func resolveProviderCostBreakdown(rec: UsageRecord, providerName: String, usage: ProviderUsage) -> ProviderCostBreakdown {
    ProviderCostBreakdown(
        estimatedUsd: resolveProviderCost(rec: rec, providerName: providerName, legacyCost: usage.estimatedCostUsd),
        actualUsd: resolveProviderActualCost(rec: rec, providerName: providerName, legacyActualCost: usage.actualCostUsd),
        unknownCostRows: resolveProviderUnknownCostRows(rec: rec, providerName: providerName)
    )
}

// MARK: - Collector runner

struct CollectorError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Result of one collector run, decoupled from how it was executed so
/// lifecycle tests can drive synthetic outcomes (R1/I2).
struct CollectorOutcome: Sendable {
    enum Kind: Equatable, Sendable {
        case success(Data)
        case failure(String)
        /// A3: collector exited 1 with the known "no Hermes Agent session store found"
        /// diagnostic. Distinct from generic failure so the UI can render a friendly
        /// empty state instead of a generic error.
        case noStores(String)
    }
    let kind: Kind
    /// Wall-clock seconds the child ran (or was allowed to run) — surfaced
    /// for tests and diagnostics.
    let elapsed: TimeInterval
}

/// Clock abstraction so deadline logic is testable without real sleeps (I2).
protocol DeadlineClock {
    func now() -> Date
}

struct SystemDeadlineClock: DeadlineClock {
    func now() -> Date { Date() }
}

/// Execution mode for a collector invocation.
enum CollectorRunMode: Equatable, Sendable {
    /// Full local scan of SQLite stores + quota snapshots (`--force` + optional `--checkpoint-db`).
    case full
    /// Lightweight quota-only refresh (`--limits-only`, skips SQLite scan and `--checkpoint-db`).
    case limitsOnly
}

/// How the collector subprocess is spawned. Production uses /usr/bin/python3;
/// tests substitute synthetic scripts (R1/I2).
protocol CollectorExecuting: Sendable {
    /// Run the collector with the given timeout and output byte caps (full mode).
    /// Returns a completed outcome — never blocks past `timeout`.
    func run(timeout: TimeInterval, maxOutputBytes: Int, maxErrorBytes: Int) -> CollectorOutcome

    /// Run the collector in the requested mode (`full` vs `limitsOnly`).
    func run(mode: CollectorRunMode, timeout: TimeInterval, maxOutputBytes: Int, maxErrorBytes: Int) -> CollectorOutcome
}

extension CollectorExecuting {
    func run(mode: CollectorRunMode, timeout: TimeInterval, maxOutputBytes: Int, maxErrorBytes: Int) -> CollectorOutcome {
        run(timeout: timeout, maxOutputBytes: maxOutputBytes, maxErrorBytes: maxErrorBytes)
    }
}

private struct MissingCollectorExecutor: CollectorExecuting {
    let reason: String

    func run(timeout: TimeInterval, maxOutputBytes: Int, maxErrorBytes: Int) -> CollectorOutcome {
        CollectorOutcome(kind: .failure(reason), elapsed: 0)
    }
}

private func makeDefaultCollectorExecutor(resourceURL: URL?,
                                          checkpointDBURL: URL?) -> CollectorExecuting {
    guard let resourceURL else {
        return MissingCollectorExecutor(
            reason: "Bundled collector script unavailable (missing app bundle resources)"
        )
    }
    return PythonCollectorExecutor(
        scriptPath: resourceURL.appendingPathComponent("collector/hermes-usage.py").path,
        checkpointDBURL: checkpointDBURL
    )
}

/// Resolve the default collector executor safely without force-unwrapping `Bundle.main.resourceURL` (#8.11),
/// wiring local delta-checkpointing to `~/Library/Application Support/ca.andrehugo.hermes-usage/delta-checkpoints.sqlite3`.
func defaultCollectorExecutor(resourceURL: URL? = Bundle.main.resourceURL,
                              checkpointDBURL: URL? = defaultCheckpointDBURL()) -> CollectorExecuting {
    makeDefaultCollectorExecutor(resourceURL: resourceURL, checkpointDBURL: checkpointDBURL)
}

enum CollectorRunner {
    /// Pipe capacity on macOS is 64 KiB (typically 16 KiB–64 KiB). The
    /// collector's payload ceiling is 256 KiB — 4x the pipe buffer — so
    /// waitUntilExit-before-read can deadlock (R1). Reading concurrently
    /// while the child runs removes the dependency on pipe capacity.
    static let defaultTimeout: TimeInterval = 30
    /// Matches the collector's MAX_RECORD_BYTES (256 KiB); anything larger
    /// means the child misbehaved.
    static let maxOutputBytes = 512 * 1024
    /// Matches CappedStderr's budget with headroom for the wrap message.
    static let maxErrorBytes = 32 * 1024

    static func trim(_ s: String, to limit: Int) -> String {
        String(s.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Shared outcome classification used by the real executor and tests.
    static func classify(exitStatus: Int32,
                         terminationReason: Process.TerminationReason = .exit,
                         timedOut: Bool,
                         outputTruncated: Bool,
                         data: Data,
                         stderrText: String,
                         elapsed: TimeInterval) -> CollectorOutcome {
        if timedOut {
            return CollectorOutcome(kind: .failure(
                "Collector timed out after \(Int(elapsed.rounded()))s and was terminated"),
                elapsed: elapsed)
        }
        if terminationReason == .uncaughtSignal {
            let err = trim(stderrText, to: 300)
            return CollectorOutcome(kind: .failure(
                "Collector terminated by signal \(exitStatus)\(err.isEmpty ? "" : ": \(err)")"),
                elapsed: elapsed)
        }
        if exitStatus != 0 {
            let err = trim(stderrText, to: 300)
            // A3: recognize the known no-store diagnostic so the UI can render
            // a friendly empty state instead of a generic error.
            if err.contains("no Hermes Agent session store found") {
                return CollectorOutcome(kind: .noStores(err), elapsed: elapsed)
            }
            return CollectorOutcome(kind: .failure(
                "Collector exit \(exitStatus)\(err.isEmpty ? "" : ": \(err)")"),
                elapsed: elapsed)
        }
        if data.isEmpty {
            let err = trim(stderrText, to: 300)
            return CollectorOutcome(kind: .failure(
                "Collector produced no output\(err.isEmpty ? "" : " (stderr: \(err))")"),
                elapsed: elapsed)
        }
        if outputTruncated {
            return CollectorOutcome(kind: .failure(
                "Collector output exceeded \(maxOutputBytes) bytes — refusing to parse a truncated payload"),
                elapsed: elapsed)
        }
        return CollectorOutcome(kind: .success(data), elapsed: elapsed)
    }
}

/// Build a sanitized environment for the bundled Python collector (#48):
/// preserves application inputs like HERMES_HOME/HOME/TZ/PATH while stripping
/// inherited Python interpreter configuration variables (PYTHON*, VIRTUAL_ENV).
func sanitizedCollectorEnvironment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
    base.filter { key, _ in
        let upper = key.uppercased()
        if upper.hasPrefix("PYTHON") || upper == "VIRTUAL_ENV" {
            return false
        }
        return true
    }
}

/// Real subprocess executor: drains stdout AND stderr on dedicated threads
/// while the child runs, enforces ONE monotonic wall-clock deadline across
/// process exit and both cancellable drains, isolates Python from inherited
/// interpreter config (-I -B + filtered env), and terminates (SIGTERM → SIGKILL)
/// an overdue child before reaping it (R1, #11, #48).
struct PythonCollectorExecutor: CollectorExecuting {
    let scriptPath: String
    let checkpointDBURL: URL?

    init(scriptPath: String, checkpointDBURL: URL? = nil) {
        self.scriptPath = scriptPath
        self.checkpointDBURL = checkpointDBURL
    }

    /// Build `/usr/bin/python3` arguments for the requested run mode.
    /// Passes `["--checkpoint-db", url.path]` on `.full` runs when configured,
    /// and NEVER passes `--checkpoint-db` on `.limitsOnly` runs.
    func buildArguments(mode: CollectorRunMode) -> [String] {
        // -I: isolated mode (ignores PYTHON* env vars, user site, script dir on sys.path)
        // -B: don't write .pyc bytecode inside the signed app bundle
        var args = ["-I", "-B", scriptPath]
        switch mode {
        case .full:
            args.append("--force")
            if let dbURL = checkpointDBURL {
                args.append(contentsOf: ["--checkpoint-db", dbURL.path])
            }
        case .limitsOnly:
            args.append("--limits-only")
        }
        return args
    }

    func run(timeout: TimeInterval,
             maxOutputBytes: Int,
             maxErrorBytes: Int) -> CollectorOutcome {
        run(mode: .full, timeout: timeout, maxOutputBytes: maxOutputBytes, maxErrorBytes: maxErrorBytes)
    }

    func run(mode: CollectorRunMode,
             timeout: TimeInterval,
             maxOutputBytes: Int,
             maxErrorBytes: Int) -> CollectorOutcome {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = buildArguments(mode: mode)
        task.environment = sanitizedCollectorEnvironment()
        let outPipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = errPipe

        let startUptime = ProcessInfo.processInfo.systemUptime
        let deadlineUptime = startUptime + max(0, timeout)

        let exitSem = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in
            exitSem.signal()
        }

        do {
            try task.run()
        } catch {
            task.terminationHandler = nil
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
            return CollectorOutcome(
                kind: .failure("Failed to start python3: \(error.localizedDescription)"),
                elapsed: 0)
        }

        // Close parent copies of write ends immediately so EOF propagates
        // accurately when the child (and any subprocess) closes them.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        // Drain both pipes on background threads while the child runs.
        // PipeReader.drain() takes exclusive ownership of closing each read handle (#8.4).
        let outReader = PipeReader(handle: outPipe.fileHandleForReading, cap: maxOutputBytes)
        let errReader = PipeReader(handle: errPipe.fileHandleForReading, cap: maxErrorBytes)
        let outThread = JoinableThread(name: "collector-stdout") { outReader.drain() }
        let errThread = JoinableThread(name: "collector-stderr") { errReader.drain() }
        outThread.start()
        errThread.start()

        let waitRemaining = max(0, deadlineUptime - ProcessInfo.processInfo.systemUptime)
        let exitedInTime = exitSem.wait(timeout: .now() + waitRemaining) == .success

        func cancelDrains() {
            outReader.cancel()
            errReader.cancel()
            _ = outThread.join(timeout: 0.5)
            _ = errThread.join(timeout: 0.5)
        }

        if !exitedInTime {
            task.terminate() // SIGTERM first, gentle shutdown
            let terminatedGracefully = exitSem.wait(timeout: .now() + 2.0) == .success
            if !terminatedGracefully && task.isRunning {
                let pid = task.processIdentifier
                if pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
            task.waitUntilExit()
            task.terminationHandler = nil
            cancelDrains()
            let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
            return CollectorOutcome(kind: .failure(
                "Collector timed out after \(Int(elapsed.rounded()))s and was terminated"),
                elapsed: elapsed)
        }

        task.waitUntilExit()
        task.terminationHandler = nil

        // Enforce the SAME monotonic deadline across both stdout and stderr drains.
        let outRemaining = max(0, deadlineUptime - ProcessInfo.processInfo.systemUptime)
        let outJoined = outThread.join(timeout: outRemaining)
        let errRemaining = max(0, deadlineUptime - ProcessInfo.processInfo.systemUptime)
        let errJoined = errThread.join(timeout: errRemaining)

        if !outJoined || !errJoined {
            cancelDrains()
            let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
            return CollectorOutcome(kind: .failure(
                "Collector timed out after \(Int(elapsed.rounded()))s while draining output"),
                elapsed: elapsed)
        }

        let outResult = outReader.completedSnapshot()
        let errResult = errReader.completedSnapshot()
        let elapsed = ProcessInfo.processInfo.systemUptime - startUptime

        guard outResult.finishedEOF && errResult.finishedEOF else {
            return CollectorOutcome(kind: .failure(
                "Collector output capture ended prematurely"),
                elapsed: elapsed)
        }

        return CollectorRunner.classify(
            exitStatus: task.terminationStatus,
            terminationReason: task.terminationReason,
            timedOut: false,
            outputTruncated: outResult.truncated,
            data: outResult.data,
            stderrText: String(data: errResult.data, encoding: .utf8) ?? "",
            elapsed: elapsed)
    }
}

/// Minimal joinable thread wrapper — blocks on a semaphore up to a monotonic
/// timeout and reports whether the thread actually completed.
final class JoinableThread {
    private let body: @Sendable () -> Void
    private let done = DispatchSemaphore(value: 0)
    private let name: String

    init(name: String, body: @escaping @Sendable () -> Void) {
        self.name = name
        self.body = body
    }

    func start() {
        let t = Thread { [body, done] in
            body()
            done.signal()
        }
        t.name = name
        t.start()
    }

    @discardableResult
    func join(timeout: TimeInterval = 10) -> Bool {
        let waitTime = max(0, timeout)
        return done.wait(timeout: .now() + waitTime) == .success
    }
}

/// Cancellable, synchronized POSIX pipe reader. Polls in short slices so
/// cancellation returns promptly without closing an fd beneath a blocked
/// read syscall or throwing uncatchable ObjC FileHandle exceptions.
/// `drain()` owns closing `handle` exclusively so no POSIX fd-reuse race can occur (#8.4).
private final class PipeReader: @unchecked Sendable {
    private let handle: FileHandle
    private let cap: Int
    private let lock = NSLock()
    private var cancelled = false
    private var data = Data()
    private var truncated = false
    private var finishedEOF = false

    init(handle: FileHandle, cap: Int) {
        self.handle = handle
        self.cap = cap
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private func isCancelled() -> Bool {
        lock.lock()
        let value = cancelled
        lock.unlock()
        return value
    }

    func drain() {
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 16384)
        var localData = Data()
        var localTruncated = false
        var hitEOF = false

        while !isCancelled() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 50)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 {
                continue
            }
            if (pfd.revents & Int16(POLLNVAL)) != 0 {
                break
            }
            let n = buf.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(fd, base, ptr.count)
            }
            if n > 0 {
                if localData.count + n > cap {
                    let room = max(0, cap - localData.count)
                    if room > 0 {
                        localData.append(contentsOf: buf[0..<room])
                    }
                    localTruncated = true
                } else {
                    localData.append(contentsOf: buf[0..<n])
                }
            } else if n == 0 {
                hitEOF = true
                break
            } else {
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
        }

        lock.lock()
        data = localData
        truncated = localTruncated
        finishedEOF = hitEOF
        lock.unlock()
    }

    func completedSnapshot() -> (data: Data, truncated: Bool, finishedEOF: Bool) {
        lock.lock()
        let snap = (data: data, truncated: truncated, finishedEOF: finishedEOF)
        lock.unlock()
        return snap
    }
}


// MARK: - Event-driven local file watching (FSEvents)

/// Classified local filesystem change under `effectiveHermesHome()`.
enum HermesFileEventKind: Equatable, Sendable {
    /// Changes solely under `usage-export/` → fast `--limits-only` quota sync.
    case usageExportOnly
    /// Changes touching `state.db*`, `profiles/`, or root store structure → full refresh.
    case localStore
}

/// Normalize a filesystem path by stripping trailing slashes (preserving "/").
private func stripTrailingSlashes(_ path: String) -> String {
    guard path.count > 1 else { return path }
    var result = path
    while result.count > 1 && result.hasSuffix("/") {
        result.removeLast()
    }
    return result
}

/// Resolve the true POSIX real path (preserving `/private` prefixes that
/// `URL.resolvingSymlinksInPath()` strips on macOS, matching CoreServices FSEvents).
/// If the target path does not exist yet, resolves its deepest existing ancestor
/// and re-appends the remaining path components.
private func posixRealPath(_ url: URL) -> String {
    let standardized = stripTrailingSlashes(url.standardizedFileURL.path)
    var probe = standardized
    var trailing: [String] = []
    while true {
        if let cPath = Darwin.realpath(probe, nil) {
            defer { Darwin.free(cPath) }
            let resolvedBase = stripTrailingSlashes(String(cString: cPath))
            if trailing.isEmpty {
                return resolvedBase
            }
            if resolvedBase == "/" {
                return "/" + trailing.reversed().joined(separator: "/")
            }
            return ([resolvedBase] + trailing.reversed()).joined(separator: "/")
        }
        let parent = (probe as NSString).deletingLastPathComponent
        let base = (probe as NSString).lastPathComponent
        if parent.isEmpty || parent == probe {
            return standardized
        }
        trailing.append(base)
        probe = parent
    }
}

/// Compute the relative path of `eventPath` beneath `hermesHome` (matching either
/// the standardized path or POSIX real path, since macOS FSEvents delivers
/// real paths such as `/private/var/...` for `/var/...`).
private func relativePathUnderHermesHome(_ eventPath: String,
                                         rawRoot: String,
                                         realRoot: String) -> String? {
    let cleaned = stripTrailingSlashes(eventPath)
    for root in (rawRoot == realRoot ? [rawRoot] : [realRoot, rawRoot]) {
        if cleaned == root {
            return ""
        }
        let prefix = root == "/" ? "/" : root + "/"
        if cleaned.hasPrefix(prefix) {
            return String(cleaned.dropFirst(prefix.count))
        }
    }
    return nil
}

/// Classify a batch of filesystem event paths under `hermesHome`.
/// - `.localStore` dominates if any path touches `state.db`, `state.db-wal`,
///   `state.db-shm`, `state.db-journal`, `profiles/` (directory or profile store files),
///   or the root `hermesHome` directory itself.
/// - `.usageExportOnly` if all relevant paths lie under `usage-export/`.
/// - `nil` if all paths are unrelated files (e.g. logs, config, `.DS_Store`).
func classifyHermesFileEventPaths(_ paths: [String], hermesHome: URL) -> HermesFileEventKind? {
    let rawRoot = stripTrailingSlashes(hermesHome.standardizedFileURL.path)
    let realRoot = posixRealPath(hermesHome)
    var sawUsageExport = false

    for rawPath in paths {
        guard let rel = relativePathUnderHermesHome(rawPath, rawRoot: rawRoot, realRoot: realRoot) else {
            continue
        }
        // Root directory created/changed/coalesced
        if rel.isEmpty {
            return .localStore
        }
        // Exported quota snapshots under usage-export/
        if rel == "usage-export" || rel.hasPrefix("usage-export/") {
            sawUsageExport = true
            continue
        }
        // Root SQLite store and WAL/SHM/journal sidecars
        if rel == "state.db" || rel == "state.db-wal" || rel == "state.db-shm" || rel == "state.db-journal" {
            return .localStore
        }
        // Profiles directory or per-profile SQLite stores
        if rel == "profiles" || rel.hasPrefix("profiles/") {
            if rel == "profiles" {
                return .localStore
            }
            let components = rel.split(separator: "/")
            // Directory-level profile change (`profiles/<name>`) or store/WAL/SHM/journal write
            if components.count == 2 {
                return .localStore
            }
            if let last = components.last {
                let name = String(last)
                if name == "state.db" || name == "state.db-wal" || name == "state.db-shm" || name == "state.db-journal" {
                    return .localStore
                }
            }
        }
    }

    return sawUsageExport ? .usageExportOnly : nil
}

/// Testable abstraction for watching local Hermes usage files.
protocol HermesFileWatcher: AnyObject, Sendable {
    func start(handler: @escaping @Sendable (HermesFileEventKind) -> Void)
    func stop()
}

/// Thread-safe callback context retained by `FSEventStreamContext` and released
/// automatically by CoreServices when `FSEventStreamRelease` runs.
private final class FSEventsCallbackBox: @unchecked Sendable {
    let hermesHome: URL
    private let lock = NSLock()
    private var cancelled = false
    private var handler: (@Sendable (HermesFileEventKind) -> Void)?

    init(hermesHome: URL, handler: @escaping @Sendable (HermesFileEventKind) -> Void) {
        self.hermesHome = hermesHome
        self.handler = handler
    }

    func cancel() {
        lock.lock()
        cancelled = true
        handler = nil
        lock.unlock()
    }

    func emit(_ kind: HermesFileEventKind) {
        lock.lock()
        let activeHandler = cancelled ? nil : handler
        lock.unlock()
        activeHandler?(kind)
    }
}

private let hermesFSEventsCallback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
    guard let info = clientCallBackInfo else { return }
    let box = Unmanaged<FSEventsCallbackBox>.fromOpaque(info).takeUnretainedValue()

    var mustRescan = false
    for i in 0..<numEvents {
        let flags = eventFlags[i]
        if (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)) != 0
            || (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0 {
            mustRescan = true
            break
        }
    }
    if mustRescan {
        box.emit(.localStore)
        return
    }

    let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
    let count = min(numEvents, CFArrayGetCount(cfArray))
    var paths: [String] = []
    paths.reserveCapacity(count)
    for i in 0..<count {
        if let rawPtr = CFArrayGetValueAtIndex(cfArray, i) {
            let cfStr = Unmanaged<CFString>.fromOpaque(rawPtr).takeUnretainedValue()
            paths.append(cfStr as String)
        }
    }

    if let kind = classifyHermesFileEventPaths(paths, hermesHome: box.hermesHome) {
        box.emit(kind)
    }
}

private let hermesFSEventsReleaseBox: CFAllocatorReleaseCallBack = { ptr in
    guard let ptr else { return }
    Unmanaged<FSEventsCallbackBox>.fromOpaque(ptr).release()
}

/// CoreServices `FSEventStream`-based local directory watcher running on a
/// dedicated serial `DispatchQueue`. Handles SQLite WAL commits (`state.db-wal`/
/// `-shm`), dynamically created profiles (`profiles/*`), and atomic quota file
/// replacements (`usage-export/*.json`), with clean leak-free teardown.
final class FSEventsHermesWatcher: HermesFileWatcher, @unchecked Sendable {
    let hermesHome: URL
    private let queue: DispatchQueue
    private let latency: CFTimeInterval
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var callbackBox: FSEventsCallbackBox?

    init(hermesHome: URL,
         latency: CFTimeInterval = 0.1,
         queue: DispatchQueue = DispatchQueue(label: "com.hermes.usage.fsevents", qos: .utility)) {
        self.hermesHome = hermesHome
        self.latency = latency
        self.queue = queue
    }

    func start(handler: @escaping @Sendable (HermesFileEventKind) -> Void) {
        stop()

        let box = FSEventsCallbackBox(hermesHome: hermesHome, handler: handler)
        let retainedPtr = Unmanaged.passRetained(box).toOpaque()
        var context = FSEventStreamContext(
            version: 0,
            info: retainedPtr,
            retain: nil,
            release: hermesFSEventsReleaseBox,
            copyDescription: nil
        )

        let watchPath = posixRealPath(hermesHome)
        let pathsToWatch = [watchPath] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes
        )

        guard let createdStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            hermesFSEventsCallback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else {
            // Stream creation failed — balance the manual passRetained above.
            Unmanaged<FSEventsCallbackBox>.fromOpaque(retainedPtr).release()
            return
        }

        FSEventStreamSetDispatchQueue(createdStream, queue)
        let started = FSEventStreamStart(createdStream)
        guard started else {
            FSEventStreamInvalidate(createdStream)
            FSEventStreamRelease(createdStream)
            return
        }

        lock.lock()
        self.stream = createdStream
        self.callbackBox = box
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let activeStream = stream
        let activeBox = callbackBox
        stream = nil
        callbackBox = nil
        lock.unlock()

        activeBox?.cancel()
        if let activeStream {
            FSEventStreamStop(activeStream)
            FSEventStreamInvalidate(activeStream)
            FSEventStreamRelease(activeStream)
        }
    }

    deinit {
        stop()
    }
}

/// Thread-safe container for `UsageModel`'s RunLoop timers, notification observers,
/// FSEvents file watcher, debounce work item, and active refresh task so
/// `nonisolated deinit` can tear them down cleanly with zero Swift 6 `-warn-concurrency` warnings.
private final class UsageModelLifecycleHandles: @unchecked Sendable {
    private let lock = NSLock()
    private var displayTimer: Timer?
    private var refreshTimer: Timer?
    private var quotaBoundaryTimer: Timer?
    private var debounceWorkItem: DispatchWorkItem?
    private var fileWatcher: HermesFileWatcher?
    private var wakeObserver: NSObjectProtocol?
    private var dayChangeObserver: NSObjectProtocol?
    private var timeZoneObserver: NSObjectProtocol?
    private var refreshTask: Task<Void, Never>?

    func setDisplayTimer(_ timer: Timer?) {
        lock.lock()
        let old = displayTimer
        displayTimer = timer
        lock.unlock()
        old?.invalidate()
    }

    func setRefreshTimer(_ timer: Timer?) {
        lock.lock()
        let old = refreshTimer
        refreshTimer = timer
        lock.unlock()
        old?.invalidate()
    }

    func setQuotaBoundaryTimer(_ timer: Timer?) {
        lock.lock()
        let old = quotaBoundaryTimer
        quotaBoundaryTimer = timer
        lock.unlock()
        old?.invalidate()
    }

    func setDebounceWorkItem(_ item: DispatchWorkItem?) {
        lock.lock()
        let old = debounceWorkItem
        debounceWorkItem = item
        lock.unlock()
        old?.cancel()
    }

    func setFileWatcher(_ watcher: HermesFileWatcher?) {
        lock.lock()
        let old = fileWatcher
        fileWatcher = watcher
        lock.unlock()
        old?.stop()
    }

    func setObservers(wake: NSObjectProtocol?, dayChange: NSObjectProtocol?, timeZone: NSObjectProtocol?) {
        lock.lock()
        wakeObserver = wake
        dayChangeObserver = dayChange
        timeZoneObserver = timeZone
        lock.unlock()
    }

    func setRefreshTask(_ task: Task<Void, Never>?, cancelPrevious: Bool = false) {
        lock.lock()
        let old = refreshTask
        refreshTask = task
        lock.unlock()
        if cancelPrevious {
            old?.cancel()
        }
    }

    func tearDown() {
        lock.lock()
        let task = refreshTask
        let dTimer = displayTimer
        let rTimer = refreshTimer
        let qTimer = quotaBoundaryTimer
        let dWork = debounceWorkItem
        let watcher = fileWatcher
        let wObs = wakeObserver
        let dObs = dayChangeObserver
        let tzObs = timeZoneObserver
        refreshTask = nil
        displayTimer = nil
        refreshTimer = nil
        quotaBoundaryTimer = nil
        debounceWorkItem = nil
        fileWatcher = nil
        wakeObserver = nil
        dayChangeObserver = nil
        timeZoneObserver = nil
        lock.unlock()

        dWork?.cancel()
        watcher?.stop()
        task?.cancel()
        dTimer?.invalidate()
        rTimer?.invalidate()
        qTimer?.invalidate()
        if let wObs {
            NSWorkspace.shared.notificationCenter.removeObserver(wObs)
        }
        if let dObs {
            NotificationCenter.default.removeObserver(dObs)
        }
        if let tzObs {
            NotificationCenter.default.removeObserver(tzObs)
        }
    }
}

@MainActor
final class UsageModel: ObservableObject {
    /// Distinct lifecycle states (R6). Separate "never loaded" from "failed
    /// with no prior record" so the menu bar can warn, and from "no data"
    /// so an empty install can show a deliberate empty state.
    /// A3: added noStores (no session stores found) and unreadable (stores
    /// exist but couldn't be read) to distinguish from generic failure.
    /// A6: added unrecognized (valid JSON but not a valid usage record).
    enum LoadState: Equatable {
        case initial
        case loading
        case success
        case noData        // collector said hasLocalStats=false (genuine emptiness)
        case noStores(String)  // A3: no session stores found at all
        case unreadable(String)  // A3: stores exist but couldn't be read (truncated+hasLocalStats=false)
        case unrecognized(String)  // A6: valid JSON but not a valid usage record
        case failed(String)  // error with no prior record
        case stale(String)   // error but prior record retained
    }

    /// Default collector executor wired to local delta checkpoints at
    /// `~/Library/Application Support/ca.andrehugo.hermes-usage/delta-checkpoints.sqlite3`.
    nonisolated static func defaultCollectorExecutor(
        resourceURL: URL? = Bundle.main.resourceURL,
        checkpointDBURL: URL? = defaultCheckpointDBURL()
    ) -> CollectorExecuting {
        makeDefaultCollectorExecutor(resourceURL: resourceURL, checkpointDBURL: checkpointDBURL)
    }

    @Published var record: UsageRecord?
    /// Independently retained account quota observations (#8, #12): preserved
    /// even when local usage stores are unreadable or local aggregates overflow.
    @Published var accounts: [AccountSnapshot]?
    /// #5.2: Count of malformed account quota entries skipped during lossy decode.
    @Published var skippedAccountCount: Int = 0
    @Published var errorText: String?
    /// Collection timestamp (parsed from producer `updatedAt`, or receipt time for legacy records).
    @Published var updatedAt: Date?
    /// Raw local accounting calendar-day string ("YYYY-MM-DD") for the retained record (#7, #8.10).
    @Published var accountingDateString: String?
    /// Local accounting calendar day resolved in the current timezone (#7, #8.10).
    /// Derived on demand from `accountingDateString` so westward timezone changes
    /// never shift a previously parsed midnight Date onto the prior local day.
    var accountingDate: Date? {
        if let dayStr = accountingDateString, let parsed = dayParser.date(from: dayStr) {
            return Calendar.current.startOfDay(for: parsed)
        }
        if let updatedAt {
            return Calendar.current.startOfDay(for: updatedAt)
        }
        return nil
    }
    @Published var isLoading = false
    @Published var loadState: LoadState = .initial
    /// True when the last refresh failed but we still show a previous record.
    @Published var isStale = false
    /// R7 + #9: lightweight display clock for time-dependent UI (day-rollover,
    /// relative-age, quota reset/expiry boundaries). Bumped every 60s, at exact
    /// quota boundaries, on popover show, and on wake; does NOT trigger collection.
    @Published var displayTick = 0
    /// A1: the measured launch scope for this session — captured once at
    /// init from the app's own environment, before any refresh. Views and
    /// the receipt derive their scope wording from it instead of asserting
    /// "All profiles" unconditionally.
    let launchScope: CollectionLaunchScope

    private var startedOnce = false
    /// Scope under which `accounts` were most recently observed (Blind Spot #1).
    private var accountsLaunchScope: CollectionLaunchScope?
    /// Timestamp when the most recent full refresh completed.
    private var lastRefreshCompletedAt: Date?
    /// Timestamp when the most recent account/quota refresh (full or `--limits-only`)
    /// completed, used to rate-limit expired-account refreshes (#8.2).
    private var lastAccountRefreshCompletedAt: Date?
    /// Coalesced dirty flag for triggers that arrive while a refresh is in flight
    /// (`.full` dominates `.limitsOnly`). Drained immediately once the active run completes.
    private(set) var pendingRefresh: CollectorRunMode?
    /// Mode of the currently running collector refresh, if any.
    private var activeRefreshMode: CollectorRunMode?
    /// Pending mode accumulated during the trailing file-watcher debounce window
    /// (`.full` dominates `.limitsOnly`).
    private var pendingDebouncedMode: CollectorRunMode?
    private var debounceGeneration: UInt64 = 0
    /// Diagnostic count of fallback refresh-timer resets (incremented after each full refresh).
    private(set) var fallbackTimerResetCount: Int = 0
    /// Dedicated non-cooperative GCD queue for blocking subprocess execution (#8.3).
    private let collectorQueue = DispatchQueue(label: "com.hermes.usage.collector", qos: .utility)
    private let lifecycleHandles = UsageModelLifecycleHandles()
    /// Executor injected for tests; production resolves from the bundle path
    /// (R1/I2 — lifecycle tests drive synthetic collectors through this).
    private let executor: CollectorExecuting
    private let collectorTimeout: TimeInterval
    private let limitsDebounceInterval: TimeInterval
    private let fullDebounceInterval: TimeInterval
    private let popoverRefreshInterval: TimeInterval
    private let refreshInterval: TimeInterval

    var effectiveAccounts: [AccountSnapshot] {
        accounts ?? record?.accounts ?? []
    }

    init(executor: CollectorExecuting? = nil,
         collectorTimeout: TimeInterval = CollectorRunner.defaultTimeout,
         launchScope: CollectionLaunchScope = captureLaunchScope(),
         fileWatcher: HermesFileWatcher? = nil,
         startFileWatcher: Bool? = nil,
         limitsDebounceInterval: TimeInterval = 0.5,
         fullDebounceInterval: TimeInterval = 1.5,
         popoverRefreshInterval: TimeInterval = 30,
         fallbackRefreshInterval: TimeInterval = 900) {
        self.executor = executor ?? Self.defaultCollectorExecutor()
        self.collectorTimeout = collectorTimeout
        self.limitsDebounceInterval = limitsDebounceInterval
        self.fullDebounceInterval = fullDebounceInterval
        self.popoverRefreshInterval = popoverRefreshInterval
        self.refreshInterval = fallbackRefreshInterval
        // A1: capture the effective environment once, before the first
        // collector run, so the scope label describes what the child will
        // actually inherit.
        self.launchScope = launchScope
        // Kick off collection immediately at launch, not on first popover open.
        startIfNeeded()
        // Real-time local FSEvents watcher (enabled automatically in production or when injected).
        let shouldWatch = startFileWatcher ?? (fileWatcher != nil || executor == nil)
        if shouldWatch {
            let watcher = fileWatcher ?? FSEventsHermesWatcher(hermesHome: effectiveHermesHome())
            lifecycleHandles.setFileWatcher(watcher)
            watcher.start { [weak self] kind in
                Task { @MainActor [weak self] in
                    self?.handleFileEvent(kind)
                }
            }
        }
        // R7: start lightweight display clock (60s interval, 5s App Nap tolerance) on .common mode.
        lifecycleHandles.setDisplayTimer(scheduleCommonTimer(interval: 60, repeats: true, tolerance: 5) { [weak self] in
            Task { @MainActor in self?.displayTick += 1 }
        })
        // #9 + #8.10 + #8.14: wake, calendar-day, and timezone observers call
        // `refreshIfStale()` once (which already triggers `handleClockOrVisibilityEvent()`).
        let wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshIfStale()
            }
        }
        let dayChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshIfStale()
            }
        }
        let timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshIfStale()
            }
        }
        lifecycleHandles.setObservers(
            wake: wakeObserver,
            dayChange: dayChangeObserver,
            timeZone: timeZoneObserver
        )
    }

    /// Schedule a timer on RunLoop.main in `.common` modes so display/quota/refresh
    /// ticks continue firing while menus or popovers are tracked.
    private func scheduleCommonTimer(interval: TimeInterval,
                                     repeats: Bool,
                                     tolerance: TimeInterval = 0,
                                     action: @escaping @Sendable () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            action()
        }
        if tolerance > 0 {
            timer.tolerance = tolerance
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// Reset the 900s fallback polling timer (with 60s App Nap tolerance) after
    /// each completed full refresh so it never double-fires right after a manual
    /// or FSEvents-driven refresh.
    private func resetFallbackRefreshTimer() {
        let tolerance = min(60, refreshInterval * 0.1)
        lifecycleHandles.setRefreshTimer(scheduleCommonTimer(interval: refreshInterval, repeats: true, tolerance: tolerance) { [weak self] in
            Task { @MainActor in self?.refresh() }
        })
        fallbackTimerResetCount += 1
    }

    deinit {
        lifecycleHandles.tearDown()
    }

    func startIfNeeded() {
        guard !startedOnce else { return }
        startedOnce = true
        start()
    }

    func start() {
        startedOnce = true
        lifecycleHandles.setRefreshTimer(nil)
        refresh()
        let tolerance = min(60, refreshInterval * 0.1)
        lifecycleHandles.setRefreshTimer(scheduleCommonTimer(interval: refreshInterval, repeats: true, tolerance: tolerance) { [weak self] in
            Task { @MainActor in self?.refresh() }
        })
    }

    /// Merge two refresh modes where `.full` always dominates `.limitsOnly`.
    private func mergeRefreshMode(_ existing: CollectorRunMode?, _ incoming: CollectorRunMode) -> CollectorRunMode {
        if existing == .full || incoming == .full { return .full }
        return .limitsOnly
    }

    /// Handle a classified local filesystem event from `HermesFileWatcher` with
    /// trailing debouncing (~0.5s for `usage-export/`, ~1.5s for SQLite stores).
    func handleFileEvent(_ kind: HermesFileEventKind) {
        let incomingMode: CollectorRunMode = (kind == .usageExportOnly) ? .limitsOnly : .full
        let effectiveMode = mergeRefreshMode(pendingDebouncedMode, incomingMode)
        pendingDebouncedMode = effectiveMode
        debounceGeneration &+= 1
        let generation = debounceGeneration

        let delay = (effectiveMode == .full) ? fullDebounceInterval : limitsDebounceInterval
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.debounceGeneration == generation else { return }
                let modeToRun = self.pendingDebouncedMode ?? effectiveMode
                self.pendingDebouncedMode = nil
                self.lifecycleHandles.setDebounceWorkItem(nil)
                switch modeToRun {
                case .full:
                    self.refresh()
                case .limitsOnly:
                    self.refreshLimitsOnly()
                }
            }
        }
        lifecycleHandles.setDebounceWorkItem(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    /// Recompute time-dependent state on popover show or system wake (#9).
    func handleClockOrVisibilityEvent(now: Date = Date()) {
        displayTick += 1
        rescheduleQuotaBoundaryTimer(now: now)
    }

    /// Called when an `expiresAt` or `resetAt` quota boundary fires: immediately
    /// refreshes UI display state AND triggers a lightweight `--limits-only`
    /// local re-read (respecting cooldown) to eliminate the 5-min expired-quota blind spot.
    func handleQuotaBoundaryReached(now: Date = Date()) {
        handleClockOrVisibilityEvent(now: now)
        let lastAcctRefresh = lastAccountRefreshCompletedAt ?? lastRefreshCompletedAt ?? updatedAt
        if shouldRefreshForStaleAccounts(
            accounts: effectiveAccounts,
            lastRefreshAt: lastAcctRefresh,
            now: now
        ) {
            refreshLimitsOnly()
        }
    }

    /// Schedule a one-shot timer for the earliest upcoming quota window reset or
    /// snapshot expiry so stale allowances disappear and local exports re-sync
    /// right at the boundary (#9).
    func rescheduleQuotaBoundaryTimer(now: Date = Date()) {
        lifecycleHandles.setQuotaBoundaryTimer(nil)
        guard let boundary = nextQuotaBoundary(accounts: effectiveAccounts, now: now) else {
            return
        }
        let delay = max(0.05, boundary.timeIntervalSince(now) + 0.05)
        lifecycleHandles.setQuotaBoundaryTimer(scheduleCommonTimer(interval: delay, repeats: false) { [weak self] in
            Task { @MainActor in
                self?.handleQuotaBoundaryReached()
            }
        })
    }

    /// Refresh on popover open/wake/midnight when data is stale:
    /// - Retry error/uninitialized states or day rollover immediately.
    /// - Refresh when data is older than `popoverRefreshInterval` (30s default),
    ///   while preserving the 60s `accountStaleRefreshCooldown` for persistently
    ///   expired accounts so repeated popover opens never cause an expired-quota storm (#8.2).
    /// - Use lightweight `--limits-only` when a quota boundary was just crossed
    ///   while local SQLite stats are still fresh (`< popoverRefreshInterval`).
    func refreshIfStale(now: Date = Date()) {
        handleClockOrVisibilityEvent(now: now)
        if isLoading && activeRefreshMode == .full { return }
        // Retry initial failures and error states
        if case .initial = loadState { refresh(); return }
        if case .failed = loadState { refresh(); return }
        // A3/A6: retry noStores, unreadable, unrecognized
        if case .noStores = loadState { refresh(); return }
        if case .unreadable = loadState { refresh(); return }
        if case .unrecognized = loadState { refresh(); return }
        if isStale || isDayStale(now: now) { refresh(); return }

        let lastAcctRefresh = lastAccountRefreshCompletedAt ?? lastRefreshCompletedAt ?? updatedAt
        let hasExpiredOrResetAcct = hasStaleOrResetAccount(accounts: effectiveAccounts, now: now)
        let localIsOlderThanPopoverThreshold: Bool = {
            guard let t = updatedAt else { return false }
            return now.timeIntervalSince(t) >= popoverRefreshInterval
        }()

        if hasExpiredOrResetAcct {
            if shouldRefreshForStaleAccounts(
                accounts: effectiveAccounts,
                lastRefreshAt: lastAcctRefresh,
                now: now
            ) {
                if localIsOlderThanPopoverThreshold {
                    refresh()
                } else {
                    refreshLimitsOnly()
                }
                return
            }
            // Persistently expired account still within 60s cooldown (#8.2):
            // suppress popover-open storm unless the full fallback interval elapsed.
            if let t = updatedAt, now.timeIntervalSince(t) >= refreshInterval {
                refresh()
            }
            return
        }

        if localIsOlderThanPopoverThreshold {
            refresh()
        }
    }

    /// True when the retained record's accounting day is not today (#7, #8.10),
    /// so "today" numbers must not silently be yesterday's.
    var isDayStale: Bool {
        isDayStale(now: Date())
    }

    func isDayStale(now: Date) -> Bool {
        isCalendarDayStale(
            accountingDateString: accountingDateString,
            updatedAt: updatedAt,
            now: now
        )
    }

    var menuBarWarning: Bool {
        // R6: warn on failure regardless of prior record
        if isStale { return true }
        if isDayStale { return true }
        let warningSummary = classifyCollectionWarnings(record)
        // #5.3: warn when any integer aggregate saturated past Int64 bounds
        if warningSummary.isSaturated { return true }
        // Warn when local collection is genuinely partial (unreadable stores, row/budget caps)
        if warningSummary.isPartialCollection { return true }
        // Warn when malformed account quota snapshots were skipped
        if skippedAccountCount > 0 { return true }
        if case .failed = loadState { return true }
        // A3/A6: warn on error states
        if case .noStores = loadState { return true }
        if case .unreadable = loadState { return true }
        if case .unrecognized = loadState { return true }
        return false
    }

    /// Apply an incoming `accounts` update using Blind Spot #1 + #11.3.3 per-provider
    /// expired-snapshot retention and #5.2 lossy skipped-account tracking.
    func applyAccountSnapshotUpdate(_ incoming: [AccountSnapshot],
                                    skippedCount: Int,
                                    scope: CollectionLaunchScope,
                                    now: Date = Date()) {
        self.accounts = mergeRetainedAccounts(
            previous: self.accounts,
            previousScope: self.accountsLaunchScope,
            incoming: incoming,
            incomingScope: scope,
            now: now
        )
        self.accountsLaunchScope = scope
        self.skippedAccountCount = skippedCount
        self.rescheduleQuotaBoundaryTimer(now: now)
    }

    func refresh() {
        if isLoading {
            pendingRefresh = mergeRefreshMode(pendingRefresh, .full)
            return
        }
        isLoading = true
        activeRefreshMode = .full
        errorText = nil
        loadState = .loading
        let executor = executor
        let timeout = collectorTimeout
        let queue = collectorQueue
        let task = Task { [weak self] in
            // R1 + #8.3: offload blocking subprocess execution to a dedicated GCD queue
            // so Swift Concurrency's cooperative thread pool is never blocked.
            let outcome: CollectorOutcome = await withCheckedContinuation { continuation in
                queue.async {
                    let result = executor.run(
                        mode: .full,
                        timeout: timeout,
                        maxOutputBytes: CollectorRunner.maxOutputBytes,
                        maxErrorBytes: CollectorRunner.maxErrorBytes
                    )
                    continuation.resume(returning: result)
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.applyRefreshOutcome(outcome)
        }
        lifecycleHandles.setRefreshTask(task, cancelPrevious: true)
    }

    /// Lightweight quota-only refresh (`--limits-only`) that updates `accounts`
    /// and quota boundary timers without rescanning local SQLite stores or
    /// disturbing retained local usage statistics.
    func refreshLimitsOnly() {
        if isLoading {
            pendingRefresh = mergeRefreshMode(pendingRefresh, .limitsOnly)
            return
        }
        isLoading = true
        activeRefreshMode = .limitsOnly
        let executor = executor
        let timeout = collectorTimeout
        let queue = collectorQueue
        let task = Task { [weak self] in
            let outcome: CollectorOutcome = await withCheckedContinuation { continuation in
                queue.async {
                    let result = executor.run(
                        mode: .limitsOnly,
                        timeout: timeout,
                        maxOutputBytes: CollectorRunner.maxOutputBytes,
                        maxErrorBytes: CollectorRunner.maxErrorBytes
                    )
                    continuation.resume(returning: result)
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.applyLimitsOnlyOutcome(outcome)
        }
        lifecycleHandles.setRefreshTask(task, cancelPrevious: true)
    }

    private func drainPendingRefreshIfNeeded() {
        guard let nextMode = pendingRefresh else { return }
        pendingRefresh = nil
        switch nextMode {
        case .full:
            refresh()
        case .limitsOnly:
            refreshLimitsOnly()
        }
    }

    private func applyLimitsOnlyOutcome(_ outcome: CollectorOutcome) {
        lifecycleHandles.setRefreshTask(nil)
        self.isLoading = false
        self.activeRefreshMode = nil
        let receivedAt = Date()
        self.lastAccountRefreshCompletedAt = receivedAt

        defer {
            drainPendingRefreshIfNeeded()
        }

        guard case .success(let data) = outcome.kind else {
            return
        }
        let decoder = JSONDecoder()
        if let quotaEnv = try? decoder.decode(QuotaFallbackEnvelope.self, from: data),
           quotaEnv.id == "hermes",
           quotaEnv.name == "Hermes Agent",
           quotaEnv.schemaVersion == 1,
           let incomingAccounts = quotaEnv.accounts {
            self.applyAccountSnapshotUpdate(
                incomingAccounts,
                skippedCount: quotaEnv.skippedAccountCount,
                scope: self.launchScope,
                now: receivedAt
            )
            self.displayTick += 1
        }
    }

    private func applyRefreshOutcome(_ outcome: CollectorOutcome) {
        lifecycleHandles.setRefreshTask(nil)
        self.isLoading = false
        self.activeRefreshMode = nil
        let receivedAt = Date()
        self.lastRefreshCompletedAt = receivedAt
        self.lastAccountRefreshCompletedAt = receivedAt

        defer {
            resetFallbackRefreshTimer()
            drainPendingRefreshIfNeeded()
        }

        switch outcome.kind {
        case .success(let data):
            let decoder = JSONDecoder()
            if let rec = try? decoder.decode(UsageRecord.self, from: data) {
                // A6 + #8.13: validate minimum record contract and pass structured failure details.
                if let validationError = validateRecordContract(rec) {
                    self.isStale = (self.record != nil)
                    self.errorText = validationError
                    self.loadState = self.record != nil ? .stale(validationError) : .unrecognized(validationError)
                    return
                }
                // #8 + #5.2 + Blind Spot #1: accept valid quota observations
                // independently of local store readability, retaining expired
                // snapshots per-provider across refreshes for the same scope.
                if let incomingAccounts = rec.accounts {
                    self.applyAccountSnapshotUpdate(
                        incomingAccounts,
                        skippedCount: rec.skippedAccountCount,
                        scope: self.launchScope,
                        now: receivedAt
                    )
                } else {
                    self.skippedAccountCount = rec.skippedAccountCount
                }
                // R6 + A3 + #6.15 + #8.13: distinguish genuine emptiness from unreadable stores
                if rec.hasLocalStats == false {
                    let warningSummary = classifyCollectionWarnings(rec)
                    if warningSummary.isPartialCollection {
                        let msg: String
                        if !warningSummary.contextReasons.isEmpty {
                            msg = "Couldn't read local usage: \(warningSummary.contextReasons.joined(separator: "; "))"
                        } else if rec.details?.truncated == true {
                            msg = "Couldn't read local usage: collection truncated before any stores could be read"
                        } else {
                            msg = "Couldn't read local usage"
                        }
                        if self.record != nil {
                            self.isStale = true
                            self.loadState = .stale(msg)
                            self.errorText = msg
                        } else {
                            self.loadState = .unreadable(msg)
                            self.isStale = false
                            self.errorText = msg
                            // F2: do NOT set record or updatedAt — an unreadable
                            // envelope is not valid local usage data (accounts above
                            // are tracked independently per #8).
                        }
                    } else {
                        self.loadState = .noData
                        self.record = rec
                        self.updatedAt = recordCollectedAt(rec, fallbackReceivedAt: receivedAt)
                        self.accountingDateString = recordAccountingDateString(rec)
                        self.isStale = false
                        self.errorText = nil
                    }
                } else {
                    self.loadState = .success
                    self.record = rec
                    self.updatedAt = recordCollectedAt(rec, fallbackReceivedAt: receivedAt)
                    self.accountingDateString = recordAccountingDateString(rec)
                    self.isStale = false
                    self.errorText = nil
                }
            } else {
                // #12 + #8 + #5.2: if full local-usage decode failed (e.g., an overflowing
                // integer in a legacy/external payload), still extract independently
                // valid quota observations when the producer identity matches.
                if let quotaEnv = try? decoder.decode(QuotaFallbackEnvelope.self, from: data),
                   quotaEnv.id == "hermes",
                   quotaEnv.name == "Hermes Agent",
                   quotaEnv.schemaVersion == 1,
                   quotaEnv.hasLocalStats != nil,
                   let incomingAccounts = quotaEnv.accounts {
                    self.applyAccountSnapshotUpdate(
                        incomingAccounts,
                        skippedCount: quotaEnv.skippedAccountCount,
                        scope: self.launchScope,
                        now: receivedAt
                    )
                }
                self.isStale = (self.record != nil)
                self.errorText = "Could not parse collector output"
                self.loadState = self.record != nil ? .stale("Could not parse collector output") : .failed("Could not parse collector output")
            }
        case .noStores(let diagnostic):
            // A3 + #11.3.3: no stores found — retain prior local stats as stale, but do
            // not falsely mark a quota-only (hasLocalStats == false) setup as stale.
            let hasPriorLocalStats = (self.record != nil && self.record?.hasLocalStats != false)
            self.isStale = hasPriorLocalStats
            self.errorText = diagnostic
            self.loadState = hasPriorLocalStats ? .stale(diagnostic) : .noStores(diagnostic)
        case .failure(let message):
            self.isStale = (self.record != nil)
            self.errorText = message
            self.loadState = self.record != nil ? .stale(message) : .failed(message)
        }
    }

    /// A6 + #8.13: validate the minimum supported record contract before accepting a
    /// result as fresh. Returns `nil` when valid, or a structured diagnostic naming
    /// the failed field(s).
    private func validateRecordContract(_ rec: UsageRecord) -> String? {
        var reasons: [String] = []
        if rec.id != "hermes" {
            reasons.append("unexpected id '\(rec.id ?? "nil")' (expected 'hermes')")
        }
        if rec.name != "Hermes Agent" {
            reasons.append("unexpected name '\(rec.name ?? "nil")' (expected 'Hermes Agent')")
        }
        if rec.schemaVersion != 1 {
            let got = rec.schemaVersion.map(String.init) ?? "nil"
            reasons.append("unsupported schemaVersion \(got) (expected 1)")
        }
        if rec.hasLocalStats == nil {
            reasons.append("missing required field 'hasLocalStats'")
        }
        guard !reasons.isEmpty else { return nil }
        return "Usage format not recognized: \(reasons.joined(separator: "; "))"
    }
}

// MARK: - Production palette & routing/presentation helpers (#21, #46)

/// Single source of truth for opaque appearance-specific sRGB colors used by
/// ContentView AND verified by the WCAG contrast contract tests (#21).
enum AppPalette {
    struct RGB: Equatable {
        let r: Double
        let g: Double
        let b: Double
        var color: Color { Color(red: r / 255.0, green: g / 255.0, blue: b / 255.0) }
    }

    static let lightBg = RGB(r: 0xF2, g: 0xF2, b: 0xF2)
    static let darkBg = RGB(r: 0x1E, g: 0x1E, b: 0x1E)

    static let lightCardBg = RGB(r: 0xFF, g: 0xFF, b: 0xFF)
    static let darkCardBg = RGB(r: 0x26, g: 0x26, b: 0x28)

    static let lightPrimary = RGB(r: 0x1D, g: 0x1D, b: 0x1F)
    static let darkPrimary = RGB(r: 0xFF, g: 0xFF, b: 0xFF)

    static let lightSecondary = RGB(r: 0x5A, g: 0x5A, b: 0x60)
    static let darkSecondary = RGB(r: 0xC7, g: 0xC7, b: 0xCC)

    static let lightTertiary = RGB(r: 0x6E, g: 0x6E, b: 0x73)
    static let darkTertiary = RGB(r: 0xB0, g: 0xB0, b: 0xB8)

    static let lightAccentOrange = RGB(r: 0xB2, g: 0x5E, b: 0x00)
    static let darkAccentOrange = RGB(r: 0xFF, g: 0x9F, b: 0x0A)

    static let lightAccentGreen = RGB(r: 0x0A, g: 0x6B, b: 0x2E)
    static let darkAccentGreen = RGB(r: 0x30, g: 0xD1, b: 0x58)

    static let lightScopedWarning = RGB(r: 0x60, g: 0x29, b: 0x00)
    static let darkScopedWarning = RGB(r: 0xFF, g: 0x9F, b: 0x0A)

    static let lightScopedCopySuccess = RGB(r: 0x00, g: 0x45, b: 0x12)
    static let darkScopedCopySuccess = RGB(r: 0x30, g: 0xD1, b: 0x58)
}

/// Pure menu bar presentation derived from model state so MenuBarLabelView is
/// thin and all visual/help/AX strings are directly unit-testable (#5.10).
struct MenuBarPresentation: Equatable {
    let symbolName: String
    let statusText: String
    let help: String
    let accessibilityLabel: String
}

func menuBarPresentation(record: UsageRecord?,
                         loadState: UsageModel.LoadState,
                         isStale: Bool,
                         isDayStale: Bool,
                         accountingDate: Date?,
                         updatedAt: Date?,
                         launchScope: CollectionLaunchScope,
                         skippedAccountCount: Int = 0,
                         availableUpdateVersion: SemVer? = nil,
                         now: Date = Date()) -> MenuBarPresentation {
    let warningSummary = classifyCollectionWarnings(record)
    let isSaturated = warningSummary.isSaturated

    let hasWarning: Bool = {
        if isStale || isDayStale || isSaturated || warningSummary.isPartialCollection || skippedAccountCount > 0 {
            return true
        }
        switch loadState {
        case .failed, .noStores, .unreadable, .unrecognized, .stale:
            return true
        default:
            return false
        }
    }()

    let symbolName = hasWarning ? "exclamationmark.triangle.fill" : "chart.bar.fill"

    let isInitialLoading: Bool = {
        switch loadState {
        case .initial:
            return true
        case .loading:
            return record == nil
        default:
            return false
        }
    }()

    // Single warning icon lives in symbolName — never duplicate "⚠︎ " inside statusText.
    // Reserve "…" strictly for initial loading; use "—" for no-data / error / unobserved tokens.
    // Append a concise stale-day cue when showing a prior day's tokens so yesterday's
    // total is never mistaken for today's.
    let statusText: String
    if let rec = record, let t = rec.todayTotalTokens {
        let base = rec.todayTokensPartial == true ? "≥ \(compactTokensFloor(t))" : compactTokens(Double(t))
        if isDayStale {
            let cue = staleDayMenuBarCue(snapshotDay: accountingDate ?? updatedAt, now: now)
            statusText = "\(base) (\(cue))"
        } else {
            statusText = base
        }
    } else if isInitialLoading {
        statusText = "…"
    } else {
        statusText = "—"
    }

    var warningReasons: [String] = []
    if case .stale = loadState {
        warningReasons.append("refresh failed (showing saved results)")
    } else if isStale {
        warningReasons.append("refresh failed (showing saved results)")
    }
    if isDayStale {
        warningReasons.append("snapshot not from today")
    }
    if isSaturated {
        warningReasons.append("counter saturated (exceeded 64-bit limit)")
    }
    switch loadState {
    case .failed:
        warningReasons.append("update failed")
    case .noStores:
        warningReasons.append("no local stores found")
    case .unreadable:
        warningReasons.append("couldn't read local usage")
    case .unrecognized:
        warningReasons.append("usage format not recognized")
    default:
        break
    }

    let age = dayAgeLabel(updatedAt: accountingDate ?? updatedAt, now: now)

    // Hover help
    var helpParts: [String] = []
    if let rec = record, let t = rec.todayTotalTokens {
        let countText = rec.todayTokensPartial == true ? "at least \(exactTokens(t))" : exactTokens(t)
        helpParts.append("\(age.capitalized): \(countText)")
    } else if isInitialLoading {
        helpParts.append("Loading usage…")
    } else if loadState == .noData || record?.hasLocalStats == false {
        helpParts.append("No local Hermes usage found")
    } else if record != nil {
        if isSaturated {
            helpParts.append("\(age.capitalized): token count exceeded 64-bit limit (counter saturated)")
        } else {
            helpParts.append("\(age.capitalized): tokens unavailable (not zero)")
        }
    }
    if !warningReasons.isEmpty {
        helpParts.append("Warning: \(warningReasons.joined(separator: "; "))")
    }
    if let fragment = warningSummary.menuBarFragment {
        helpParts.append(fragment)
    }
    if skippedAccountCount > 0 {
        let plural = skippedAccountCount == 1 ? "snapshot" : "snapshots"
        helpParts.append("Skipped \(skippedAccountCount) unreadable quota \(plural)")
    }
    helpParts.append(scopeDescription(launchScope: launchScope))
    if let u = updatedAt {
        helpParts.append("Updated \(relativeAgeFormatter.localizedString(for: u, relativeTo: now))")
    }
    helpParts.append("Estimated, not billed")
    if let updateVersion = availableUpdateVersion {
        helpParts.append("Update \(updateVersion.tagString) available")
    }

    // Exact-count Accessibility label (A8: never compact rounded values, no raw warning glyphs)
    var axParts: [String] = []
    if let rec = record, let t = rec.todayTotalTokens {
        let countText = rec.todayTokensPartial == true ? "at least \(exactTokens(t))" : exactTokens(t)
        axParts.append("Hermes usage: \(countText), \(age)")
    } else if isInitialLoading {
        axParts.append("Hermes usage: loading")
    } else if loadState == .noData || record?.hasLocalStats == false {
        axParts.append("Hermes usage: no local data")
    } else if record != nil {
        if isSaturated {
            axParts.append("Hermes usage: token count exceeded 64-bit limit (counter saturated), \(age)")
        } else {
            axParts.append("Hermes usage: tokens unavailable (not zero), \(age)")
        }
    } else {
        axParts.append("Hermes usage: unavailable")
    }
    if !warningReasons.isEmpty {
        axParts.append("warning: \(warningReasons.joined(separator: "; "))")
    }
    if let fragment = warningSummary.menuBarFragment {
        let lowered = fragment.prefix(1).lowercased() + fragment.dropFirst()
        axParts.append(lowered)
    }
    if skippedAccountCount > 0 {
        let plural = skippedAccountCount == 1 ? "snapshot" : "snapshots"
        axParts.append("skipped \(skippedAccountCount) unreadable quota \(plural)")
    }
    if let updateVersion = availableUpdateVersion {
        axParts.append("Update \(updateVersion.tagString) available")
    }

    return MenuBarPresentation(
        symbolName: symbolName,
        statusText: statusText,
        help: helpParts.joined(separator: " · "),
        accessibilityLabel: axParts.joined(separator: ", ")
    )
}

@MainActor
func menuBarPresentation(model: UsageModel,
                         availableUpdateVersion: SemVer? = nil,
                         now: Date = Date()) -> MenuBarPresentation {
    _ = model.displayTick
    return menuBarPresentation(
        record: model.record,
        loadState: model.loadState,
        isStale: model.isStale,
        isDayStale: model.isDayStale(now: now),
        accountingDate: model.accountingDate,
        updatedAt: model.updatedAt,
        launchScope: model.launchScope,
        skippedAccountCount: model.skippedAccountCount,
        availableUpdateVersion: availableUpdateVersion,
        now: now
    )
}

// MARK: - Daily GitHub auto-updater presentation helpers

/// Formats a non-empty version string with a leading lowercase `"v"` (e.g. `"1.3.1"` → `"v1.3.1"`),
/// returning `nil` for empty or `"version unavailable"` placeholders.
func formatUpdateVersionTag(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.lowercased() != "version unavailable" else {
        return nil
    }
    if trimmed.hasPrefix("v") {
        return trimmed
    }
    if trimmed.hasPrefix("V") {
        return "v" + trimmed.dropFirst()
    }
    return "v\(trimmed)"
}

/// Pure presentation model for the popover update banner so ContentView stays thin
/// and every AutoUpdater state transition is directly unit-testable.
struct UpdateBannerPresentation: Equatable {
    enum Kind: Equatable {
        case available
        case inProgress
        case failed
        case checking
        case upToDate
    }

    let kind: Kind
    let title: String
    let detail: String?
    let primaryActionTitle: String?
    let showProgress: Bool
    let showReleaseNotes: Bool
    let showLater: Bool
    let showSkip: Bool
    let showDismiss: Bool
    let isPrimaryActionDisabled: Bool
    let accessibilityLabel: String
}

/// Derives the popover update banner presentation from `AutoUpdater` state.
/// Returns `nil` when no banner should be shown (e.g. `.idle`, silent background
/// `.checking`/`.upToDate`, or a dismissed/skipped release).
func updateBannerPresentation(
    state: UpdateState,
    currentVersionDisplay: String,
    dismissedForSessionVersion: SemVer? = nil,
    skippedVersion: SemVer? = nil,
    isFailureDismissed: Bool = false,
    showManualCheckFeedback: Bool = false
) -> UpdateBannerPresentation? {
    switch state {
    case .idle:
        return nil

    case .checking:
        guard showManualCheckFeedback else { return nil }
        return UpdateBannerPresentation(
            kind: .checking,
            title: "Checking for updates…",
            detail: nil,
            primaryActionTitle: nil,
            showProgress: true,
            showReleaseNotes: false,
            showLater: false,
            showSkip: false,
            showDismiss: false,
            isPrimaryActionDisabled: true,
            accessibilityLabel: "Checking for updates"
        )

    case .upToDate:
        guard showManualCheckFeedback else { return nil }
        let detail: String
        if let curTag = formatUpdateVersionTag(currentVersionDisplay) {
            detail = "Hermes Usage \(curTag) is up to date."
        } else {
            detail = "No newer release is available."
        }
        return UpdateBannerPresentation(
            kind: .upToDate,
            title: "You're up to date",
            detail: detail,
            primaryActionTitle: nil,
            showProgress: false,
            showReleaseNotes: false,
            showLater: false,
            showSkip: false,
            showDismiss: true,
            isPrimaryActionDisabled: false,
            accessibilityLabel: "You're up to date. \(detail)"
        )

    case .available(let release):
        if dismissedForSessionVersion == release.version || skippedVersion == release.version {
            return nil
        }
        let newTag = release.version.tagString
        let curTag = formatUpdateVersionTag(currentVersionDisplay)
        let detail: String? = (curTag != nil && curTag != newTag) ? "\(curTag!) → \(newTag)" : nil
        let ax = detail.map { "Update available: \(newTag), \($0)" } ?? "Update available: \(newTag)"
        return UpdateBannerPresentation(
            kind: .available,
            title: "Update available: \(newTag)",
            detail: detail,
            primaryActionTitle: "Install & Restart",
            showProgress: false,
            showReleaseNotes: true,
            showLater: true,
            showSkip: true,
            showDismiss: false,
            isPrimaryActionDisabled: false,
            accessibilityLabel: ax
        )

    case .downloading(let release):
        let tag = release.version.tagString
        return UpdateBannerPresentation(
            kind: .inProgress,
            title: "Downloading \(tag)…",
            detail: nil,
            primaryActionTitle: nil,
            showProgress: true,
            showReleaseNotes: false,
            showLater: false,
            showSkip: false,
            showDismiss: false,
            isPrimaryActionDisabled: true,
            accessibilityLabel: "Downloading update \(tag)"
        )

    case .verifying(let release):
        let tag = release.version.tagString
        return UpdateBannerPresentation(
            kind: .inProgress,
            title: "Verifying signature…",
            detail: tag,
            primaryActionTitle: nil,
            showProgress: true,
            showReleaseNotes: false,
            showLater: false,
            showSkip: false,
            showDismiss: false,
            isPrimaryActionDisabled: true,
            accessibilityLabel: "Verifying signature for update \(tag)"
        )

    case .installing(let release):
        let tag = release.version.tagString
        return UpdateBannerPresentation(
            kind: .inProgress,
            title: "Installing & restarting…",
            detail: tag,
            primaryActionTitle: nil,
            showProgress: true,
            showReleaseNotes: false,
            showLater: false,
            showSkip: false,
            showDismiss: false,
            isPrimaryActionDisabled: true,
            accessibilityLabel: "Installing update \(tag) and restarting"
        )

    case .failed(let message, let release):
        if isFailureDismissed {
            return nil
        }
        if let release, dismissedForSessionVersion == release.version {
            return nil
        }
        let title = release.map { "Update \($0.version.tagString) failed" } ?? "Update check failed"
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = trimmed.isEmpty ? "An unexpected error occurred." : trimmed
        return UpdateBannerPresentation(
            kind: .failed,
            title: title,
            detail: detail,
            primaryActionTitle: "Retry",
            showProgress: false,
            showReleaseNotes: true,
            showLater: false,
            showSkip: false,
            showDismiss: true,
            isPrimaryActionDisabled: false,
            accessibilityLabel: "\(title). \(detail)"
        )
    }
}

/// Returns the available update version to surface in the menu bar tooltip/AX label,
/// strictly when an update is `.available` AND the banner is visible (respects Skip/Later
/// and avoids announcing "available" during active install or failed states).
func menuBarAvailableUpdateVersion(state: UpdateState, isUpdateBannerVisible: Bool) -> SemVer? {
    guard case .available(let release) = state, isUpdateBannerVisible else {
        return nil
    }
    return release.version
}

/// Menu item title for the footer More (`...`) menu update action.
/// When the currently available release has been skipped, offers "Check for Updates…"
/// so the user always has a UI path to manually re-check and clear the skip.
func updateMenuItemTitle(state: UpdateState, skippedVersion: SemVer? = nil) -> String {
    switch state {
    case .idle, .upToDate, .failed:
        return "Check for Updates…"
    case .checking:
        return "Checking for Updates…"
    case .available(let release):
        if skippedVersion == release.version {
            return "Check for Updates…"
        }
        return "Install Update \(release.version.tagString)…"
    case .downloading(let release):
        return "Downloading \(release.version.tagString)…"
    case .verifying(let release):
        return "Verifying \(release.version.tagString)…"
    case .installing(let release):
        return "Installing \(release.version.tagString)…"
    }
}

/// True when clicking the More menu update item should immediately install the available
/// release rather than running a manual check (false when the release was skipped).
func shouldInstallFromUpdateMenu(state: UpdateState, skippedVersion: SemVer? = nil) -> Bool {
    guard case .available(let release) = state else { return false }
    return skippedVersion != release.version
}

/// Pure presentation model for the About panel's update status and action row.
struct AboutUpdatePresentation: Equatable {
    let statusText: String
    let actionTitle: String
    let isActionDisabled: Bool
    let isInstallAction: Bool
    let showOpenReleasePage: Bool
}

func aboutUpdatePresentation(
    state: UpdateState,
    currentVersionDisplay: String,
    isAutomaticCheckEnabled: Bool = true,
    skippedVersion: SemVer? = nil
) -> AboutUpdatePresentation {
    switch state {
    case .idle:
        return AboutUpdatePresentation(
            statusText: isAutomaticCheckEnabled
                ? "Checks GitHub releases automatically once a day."
                : "Automatic checks paused for untagged builds.",
            actionTitle: "Check for Updates…",
            isActionDisabled: false,
            isInstallAction: false,
            showOpenReleasePage: false
        )
    case .checking:
        return AboutUpdatePresentation(
            statusText: "Checking for updates…",
            actionTitle: "Checking…",
            isActionDisabled: true,
            isInstallAction: false,
            showOpenReleasePage: false
        )
    case .upToDate:
        let versionSuffix = formatUpdateVersionTag(currentVersionDisplay).map { " (\($0))" } ?? ""
        return AboutUpdatePresentation(
            statusText: "Up to date\(versionSuffix)",
            actionTitle: "Check for Updates…",
            isActionDisabled: false,
            isInstallAction: false,
            showOpenReleasePage: false
        )
    case .available(let release):
        let tag = release.version.tagString
        if skippedVersion == release.version {
            let suffix = isAutomaticCheckEnabled
                ? "Checks automatically for newer releases."
                : "Automatic checks paused for untagged builds."
            return AboutUpdatePresentation(
                statusText: "Skipped \(tag) · \(suffix)",
                actionTitle: "Check for Updates…",
                isActionDisabled: false,
                isInstallAction: false,
                showOpenReleasePage: false
            )
        }
        return AboutUpdatePresentation(
            statusText: "Update available: \(tag)",
            actionTitle: "Install \(tag) & Restart",
            isActionDisabled: false,
            isInstallAction: true,
            showOpenReleasePage: true
        )
    case .downloading(let release):
        return AboutUpdatePresentation(
            statusText: "Downloading \(release.version.tagString)…",
            actionTitle: "Downloading…",
            isActionDisabled: true,
            isInstallAction: false,
            showOpenReleasePage: false
        )
    case .verifying(let release):
        return AboutUpdatePresentation(
            statusText: "Verifying signature for \(release.version.tagString)…",
            actionTitle: "Verifying…",
            isActionDisabled: true,
            isInstallAction: false,
            showOpenReleasePage: false
        )
    case .installing(let release):
        return AboutUpdatePresentation(
            statusText: "Installing \(release.version.tagString) & restarting…",
            actionTitle: "Installing…",
            isActionDisabled: true,
            isInstallAction: false,
            showOpenReleasePage: false
        )
    case .failed(let message, let release):
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = trimmed.isEmpty ? "An unexpected error occurred." : trimmed
        if let release {
            let tag = release.version.tagString
            return AboutUpdatePresentation(
                statusText: "Update \(tag) failed: \(summary)",
                actionTitle: "Install \(tag) & Restart",
                isActionDisabled: false,
                isInstallAction: true,
                showOpenReleasePage: true
            )
        }
        return AboutUpdatePresentation(
            statusText: "Update check failed: \(summary)",
            actionTitle: "Check for Updates…",
            isActionDisabled: false,
            isInstallAction: false,
            showOpenReleasePage: true
        )
    }
}

/// Tracks whether the popover should display manual-check feedback (`.checking` /
/// `.upToDate`). Resets on popover close (`onDisappear`), on non-check states, and
/// when a subsequent silent background check starts after a prior manual check
/// already settled on `.upToDate` (#8.8).
enum ManualUpdateCheckBannerState: Equatable {
    case inactive
    case awaitingResult
    case showingUpToDate

    var showsFeedback: Bool {
        self != .inactive
    }

    mutating func beginManualCheck() {
        self = .awaitingResult
    }

    mutating func reset() {
        self = .inactive
    }

    mutating func handleUpdaterStateChange(_ state: UpdateState) {
        switch state {
        case .checking:
            // Keep feedback active only for the in-flight manual check; a new
            // `.checking` transition after `.upToDate` is a background check.
            if self != .awaitingResult {
                self = .inactive
            }
        case .upToDate:
            if self == .awaitingResult {
                self = .showingUpToDate
            }
        case .idle, .available, .downloading, .verifying, .installing, .failed:
            self = .inactive
        }
    }
}

/// Pure routing decision for `ContentView.mainContent` (#8.1).
/// Routes `.loading` (when retained `record` or `accounts` exist), `.success`,
/// and `.stale` through the exact same `.populated` structural branch so
/// refreshes never collapse expanded `DisclosureGroup`s.
enum MainContentRoute: Equatable {
    case loadingPlaceholder
    case populated
    case noStores(String)
    case unreadable(String)
    case unrecognized(String)
    case failed(String)
    case noData
}

func mainContentRoute(loadState: UsageModel.LoadState,
                      record: UsageRecord?,
                      accounts: [AccountSnapshot]) -> MainContentRoute {
    if shouldShowLoadingPlaceholder(loadState: loadState, record: record, accounts: accounts) {
        return .loadingPlaceholder
    }
    switch loadState {
    case .initial:
        return .loadingPlaceholder
    case .loading, .success, .stale:
        return .populated
    case .noStores(let diagnostic):
        return .noStores(diagnostic)
    case .unreadable(let diagnostic):
        return .unreadable(diagnostic)
    case .unrecognized(let diagnostic):
        return .unrecognized(diagnostic)
    case .failed(let diagnostic):
        return .failed(diagnostic)
    case .noData:
        return .noData
    }
}

/// Production routing predicate for full-panel loading placeholder (#5.12).
/// Only blocks the panel when no retained local record or account snapshots exist;
/// subsequent refreshes keep existing content visible alongside the header spinner.
func shouldShowLoadingPlaceholder(loadState: UsageModel.LoadState,
                                  record: UsageRecord?,
                                  accounts: [AccountSnapshot]) -> Bool {
    switch loadState {
    case .initial:
        return true
    case .loading:
        return record == nil && accounts.isEmpty
    default:
        return false
    }
}

/// Production routing predicate for displaying the Account Quotas section (#8, #21, #5.12, #5.2).
/// Consumed directly by ContentView.mainContent and driven directly by tests.
func shouldShowAccountsSection(loadState: UsageModel.LoadState,
                               record: UsageRecord?,
                               accounts: [AccountSnapshot],
                               skippedAccountCount: Int = 0) -> Bool {
    let hasAccountSurface = !accounts.isEmpty || skippedAccountCount > 0
    switch loadState {
    case .noData:
        return hasAccountSurface
    case .unreadable, .failed, .noStores, .unrecognized:
        return hasAccountSurface
    case .success, .stale, .loading:
        if record?.hasLocalStats == false {
            return hasAccountSurface
        }
        return record != nil || hasAccountSurface
    case .initial:
        return false
    }
}

/// Production display helper for today's token cell (#21, A7, R3 #3, #5.3).
func todayTokensCellDisplay(_ rec: UsageRecord) -> (value: String, help: String) {
    if let t = rec.todayTotalTokens {
        if rec.todayTokensPartial == true {
            return ("≥ \(compactTokensFloor(t))", "At least \(exactTokens(t)) (some token counts unavailable)")
        }
        return (compactTokens(Double(t)), exactTokens(t))
    }
    return ("—", nilTokenHelpText(saturated: isRecordSaturated(rec)))
}

/// Production display helper for the Collected-history Tokens chip (#21, #46, R2 #2, R2 #9, R3 #3, A7, #5.3).
func totalsTokensDisplay(_ rec: UsageRecord) -> (value: String, help: String, isPartial: Bool) {
    let saturated = isRecordSaturated(rec)
    if let recorded = rec.details?.totals?.tokens {
        let recordedPartial = (rec.details?.totals?.partialTokens == true)
            || (rec.details?.totals?.partialTokens == nil
                && rec.modelUsage?.values.contains(where: { $0.hasPartialCoreComponent }) == true)
        if recordedPartial {
            return ("≥ \(compactTokensFloor(recorded))",
                    "At least \(exactTokens(recorded)) (some token counts unavailable)",
                    true)
        }
        return (compactTokens(Double(recorded)), exactTokens(recorded), false)
    }
    guard rec.details?.totals == nil,
          let models = rec.modelUsage,
          models.values.contains(where: { $0.hasAnyComponent }) else {
        return ("—", nilTokenHelpText(saturated: saturated), false)
    }
    var sum = 0
    var partial = false
    for mu in models.values {
        if !mu.hasAnyComponent {
            partial = true
            continue
        }
        guard let modelTotal = mu.checkedTotalTokens else {
            return ("—", "Total tokens unavailable (count exceeds display limit)", false)
        }
        let (next, overflow) = sum.addingReportingOverflow(modelTotal)
        if overflow {
            return ("—", "Total tokens unavailable (count exceeds display limit)", false)
        }
        sum = next
        if mu.isPartiallyObserved {
            partial = true
        }
    }
    if partial {
        return ("≥ \(compactTokensFloor(sum))",
                "At least \(exactTokens(sum)) (some token components unavailable)",
                true)
    }
    return (compactTokens(Double(sum)), exactTokens(sum), false)
}

/// Production display helper for the Collected-history Reported calls chip (#8.14).
/// Formats large call counts compactly via `compactTokens` so the 90pt chip never
/// clips, while preserving exact count and proper singular/plural in help and AX.
func totalsCallsDisplay(_ rec: UsageRecord) -> (value: String, help: String) {
    guard let calls = rec.details?.totals?.calls else {
        return ("—", "Reported calls unavailable")
    }
    let unit = calls == 1 ? "call" : "calls"
    return (compactTokens(Double(calls)), "\(tokenCountString(calls)) reported \(unit)")
}

/// Production display helper for a provider row's token column (#21, A7, R3 #3, #5.3).
func providerTokensDisplay(_ usage: ProviderUsage, saturated: Bool = false) -> (value: String, help: String) {
    if let t = usage.tokens {
        if usage.tokensPartial == true {
            return ("≥ \(compactTokensFloor(t))", "At least \(exactTokens(t)) (some token counts unavailable)")
        }
        return (compactTokens(Double(t)), exactTokens(t))
    }
    return ("—", nilTokenHelpText(saturated: saturated))
}

/// Production display helper for a single model token component (#46, R2 #8).
func modelComponentDisplay(_ value: Int?, partial: Bool = false) -> String {
    guard let value = value else { return "—" }
    return partial ? "≥ \(tokenCountString(value))" : tokenCountString(value)
}

/// Production accessibility text for a single model token component (#46, R2 #8).
func modelComponentAccessibilityValue(_ value: Int?, partial: Bool = false) -> String {
    guard let value = value else { return "unavailable" }
    return partial ? "at least \(tokenCountString(value)) (partial)" : tokenCountString(value)
}

/// Pure hover/AX help text for a single day in WeekBars (#5.3).
func weekBarHelp(_ day: RecentDay, saturated: Bool = false) -> String {
    if let count = day.messageCount {
        if day.partial == true {
            return "\(day.date) · At least \(exactTokens(count)) (some token counts unavailable)"
        }
        return "\(day.date) · \(exactTokens(count))"
    }
    if saturated {
        return "\(day.date) · Token count exceeded 64-bit limit (counter saturated)"
    }
    return "\(day.date) · Tokens unavailable"
}

/// #5.17: Distinct visual state for a WeekBars column so observed `0` never
/// looks identical to missing `nil`.
enum WeekBarState: Equatable {
    case positive(Int)
    case observedZero
    case missing
}

func weekBarState(_ day: RecentDay) -> WeekBarState {
    guard let count = day.messageCount else { return .missing }
    return count > 0 ? .positive(count) : .observedZero
}

func weekBarTopLabel(_ day: RecentDay) -> String {
    guard let count = day.messageCount else { return "—" }
    return day.partial == true ? "≥ \(compactTokensFloor(count))" : compactTokens(Double(count))
}

/// #5.14: Qualify the 7-day section header when `isDayStale` is true instead of
/// presenting an unqualified "Last 7 days" over a stale snapshot.
func weekSectionHeader(days: [RecentDay]?,
                       isDayStale: Bool,
                       accountingDate: Date?,
                       updatedAt: Date?) -> String {
    guard isDayStale else {
        return "Last 7 days — estimated tokens"
    }
    if let endDate = days?.map(\.date).filter({ !$0.isEmpty }).max() {
        return "7 days ending \(endDate) — estimated tokens"
    }
    if let date = accountingDate ?? updatedAt {
        return "7 days ending \(dayParser.string(from: date)) — estimated tokens"
    }
    return "Last 7 days (stale) — estimated tokens"
}

/// #5.14: 7-day subtotal and daily average summary.
/// Floors with `≥` when any observed day is partial or when missing (`nil`) days
/// are present, and divides the daily average ONLY by observed non-nil days so
/// missing days are never treated as observed zero.
struct WeekSummary: Equatable {
    let totalTokens: Int?
    let dailyAverage: Int?
    let observedDays: Int
    let missingDays: Int
    let hasPartialDay: Bool
    let displayText: String
    let help: String
    let accessibilityLabel: String
}

func weekSummary(days: [RecentDay], saturated: Bool = false) -> WeekSummary? {
    guard !days.isEmpty else { return nil }
    let observed = days.compactMap { day -> (count: Int, partial: Bool)? in
        guard let count = day.messageCount else { return nil }
        return (count, day.partial == true)
    }
    let observedCount = observed.count
    let missingCount = days.count - observedCount

    if observedCount == 0 {
        let reason = saturated
            ? "7-day tokens unavailable (counter saturated — exceeded 64-bit limit)"
            : "7-day tokens unavailable for all \(days.count) \(days.count == 1 ? "day" : "days")"
        return WeekSummary(
            totalTokens: nil,
            dailyAverage: nil,
            observedDays: 0,
            missingDays: missingCount,
            hasPartialDay: false,
            displayText: "7d total — · Avg —/day",
            help: reason,
            accessibilityLabel: reason
        )
    }

    var sum = 0
    for entry in observed {
        let (next, overflow) = sum.addingReportingOverflow(entry.count)
        if overflow {
            let reason = "7-day total unavailable (count exceeds display limit)"
            return WeekSummary(
                totalTokens: nil,
                dailyAverage: nil,
                observedDays: observedCount,
                missingDays: missingCount,
                hasPartialDay: observed.contains { $0.partial },
                displayText: "7d total — · Avg —/day",
                help: reason,
                accessibilityLabel: reason
            )
        }
        sum = next
    }

    let hasPartial = observed.contains { $0.partial }
    let hasMissing = missingCount > 0
    let isTotalLowerBound = hasPartial || hasMissing

    let totalCompact = isTotalLowerBound ? "≥ \(compactTokensFloor(sum))" : compactTokens(Double(sum))
    let observedWord = observedCount == 1 ? "day" : "days"
    let missingWord = missingCount == 1 ? "day" : "days"

    // Exact integer daily average over observed non-nil days only:
    // floor when partial (true lower bound), exact rounded integer otherwise.
    let exactAvg: Int
    let avgCompact: String
    if hasPartial {
        exactAvg = sum / observedCount
        avgCompact = "≥ \(compactTokensFloor(exactAvg))/day"
    } else {
        let q = sum / observedCount
        let rem = sum % observedCount
        exactAvg = (rem * 2 >= observedCount) ? q + 1 : q
        avgCompact = "\(compactTokens(Double(sum) / Double(observedCount)))/day"
    }

    let avgDisplay = hasMissing ? "\(avgCompact) (\(observedCount)d)" : avgCompact
    let displayText = "7d total \(totalCompact) · Avg \(avgDisplay)"

    let totalQualification: String
    if hasPartial && hasMissing {
        totalQualification = " (some days partial; \(missingCount) \(missingWord) unavailable)"
    } else if hasPartial {
        totalQualification = " (some days partial)"
    } else if hasMissing {
        totalQualification = " (\(missingCount) \(missingWord) unavailable)"
    } else {
        totalQualification = ""
    }

    let totalExactPhrase = isTotalLowerBound
        ? "at least \(exactTokens(sum))\(totalQualification)"
        : exactTokens(sum)

    let avgExactPhrase: String
    if hasPartial {
        avgExactPhrase = "at least \(tokenCountString(exactAvg)) tokens/day across \(observedCount) observed \(observedWord)"
    } else {
        avgExactPhrase = "\(tokenCountString(exactAvg)) tokens/day across \(observedCount) observed \(observedWord)"
    }

    let missingNote = hasMissing ? " (\(missingCount) \(missingWord) unavailable; not counted as zero)" : ""
    let help = "7-day total: \(totalExactPhrase) · Daily average: \(avgExactPhrase)\(missingNote)"
    let ax = "7-day total \(totalExactPhrase), daily average \(avgExactPhrase.replacingOccurrences(of: "tokens/day", with: "tokens per day"))\(missingNote)"

    return WeekSummary(
        totalTokens: sum,
        dailyAverage: exactAvg,
        observedDays: observedCount,
        missingDays: missingCount,
        hasPartialDay: hasPartial,
        displayText: displayText,
        help: help,
        accessibilityLabel: ax
    )
}

// MARK: - Weekly bar chart

struct WeekBars: View {
    let days: [RecentDay]
    let palettePrimary: Color
    let paletteSecondary: Color
    var saturated: Bool = false
    /// Stored calendar-day string ("YYYY-MM-DD") so SwiftUI struct diffing
    /// re-renders the "Today" highlight across midnight (#8.6).
    var todayString: String = dayParser.string(from: Date())

    private var maxTokens: Double {
        max(Double(days.compactMap { $0.messageCount }.max() ?? 0), 1)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            ForEach(Array(days.enumerated()), id: \.element.date) { _, day in
                VStack(spacing: 4) {
                    VStack(spacing: 3) {
                        Text(weekBarTopLabel(day))
                            .font(.caption2.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(paletteSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .accessibilityHidden(true)
                        barShape(day)
                            .frame(maxWidth: 32)
                            .accessibilityHidden(true)
                    }
                    .frame(height: 60, alignment: .bottom)
                    Text(dayLabel(day.date))
                        .font(.caption2.weight(isToday(day.date) ? .bold : .regular))
                        .foregroundStyle(isToday(day.date) ? palettePrimary : paletteSecondary)
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity)
                .help(barHelp(day))
                .accessibilityElement()
                .accessibilityLabel(barHelp(day))
            }
        }
    }

    @ViewBuilder
    private func barShape(_ day: RecentDay) -> some View {
        switch weekBarState(day) {
        case .positive(let count):
            RoundedRectangle(cornerRadius: 3)
                .fill(isToday(day.date) ? Color.accentColor : Color.secondary.opacity(0.45))
                .frame(height: max(3, 44 * Double(count) / maxTokens))
        case .observedZero:
            // Solid 2pt baseline tick for observed zero (distinct from missing nil)
            RoundedRectangle(cornerRadius: 1)
                .fill(isToday(day.date) ? Color.accentColor : Color.secondary.opacity(0.25))
                .frame(height: 2)
        case .missing:
            // Hollow dashed placeholder for missing/unobserved nil days (#5.17)
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                .foregroundStyle(isToday(day.date) ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.35))
                .frame(height: 6)
        }
    }

    private func isToday(_ dateStr: String) -> Bool {
        dateStr == todayString
    }

    private func dayLabel(_ dateStr: String) -> String {
        if isToday(dateStr) { return "Today" }
        guard let d = dayParser.date(from: dateStr) else { return "" }
        return weekdayFormatter.string(from: d)
    }

    private func barHelp(_ day: RecentDay) -> String {
        weekBarHelp(day, saturated: saturated)
    }
}

// MARK: - Content view

struct ContentView: View {
    @EnvironmentObject var model: UsageModel
    @EnvironmentObject var updater: AutoUpdater
    @Environment(\.colorScheme) private var colorScheme
    // t_c9ec490a: opens the About window scene declared in HermesUsageApp.
    @Environment(\.openWindow) private var openWindow
    @State private var showAllModels = false
    @State private var clipboardCopied = false
    @State private var clipboardError: String?
    @State private var feedbackTimer: DispatchWorkItem?
    @State private var manualUpdateCheckState: ManualUpdateCheckBannerState = .inactive

    // MARK: - Opaque appearance-specific palette (from AppPalette single source of truth)
    private var panelBackground: Color {
        (colorScheme == .dark ? AppPalette.darkBg : AppPalette.lightBg).color
    }
    private var cardBackground: Color {
        (colorScheme == .dark ? AppPalette.darkCardBg : AppPalette.lightCardBg).color
    }
    private var cardBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }
    private var subtleInsetFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.04)
    }
    private var hairlineDivider: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }
    private var palettePrimary: Color {
        (colorScheme == .dark ? AppPalette.darkPrimary : AppPalette.lightPrimary).color
    }
    private var paletteSecondary: Color {
        (colorScheme == .dark ? AppPalette.darkSecondary : AppPalette.lightSecondary).color
    }
    private var paletteTertiary: Color {
        (colorScheme == .dark ? AppPalette.darkTertiary : AppPalette.lightTertiary).color
    }
    private var paletteAccentOrange: Color {
        (colorScheme == .dark ? AppPalette.darkAccentOrange : AppPalette.lightAccentOrange).color
    }
    private var paletteAccentGreen: Color {
        (colorScheme == .dark ? AppPalette.darkAccentGreen : AppPalette.lightAccentGreen).color
    }
    private var scopedWarningText: Color {
        (colorScheme == .dark ? AppPalette.darkScopedWarning : AppPalette.lightScopedWarning).color
    }
    private var scopedCopySuccessText: Color {
        (colorScheme == .dark ? AppPalette.darkScopedCopySuccess : AppPalette.lightScopedCopySuccess).color
    }

    @ViewBuilder
    private func sectionCard<Content: View>(spacing: CGFloat = 8, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 0.75)
        )
    }

    private func collapsibleSectionHeader(title: String, systemImage: String, count: Int, scopeTag: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palettePrimary)
                .lineLimit(1)
            Text("\(count)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(paletteSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(subtleInsetFill))
            Spacer(minLength: 4)
            Text(scopeTag)
                .font(.caption2)
                .foregroundStyle(paletteTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .contentShape(Rectangle())
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            // A3/A6: error banner only for stale (prior record retained).
            // F1: .failed now renders its own full diagnostic in failedSection.
            if case .stale = model.loadState {
                staleBanner(model.errorText ?? "Update failed")
            }
            if let banner = currentUpdateBannerPresentation {
                updateBannerCard(banner)
            }
            Divider()
                .padding(.horizontal, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    mainContent
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .frame(height: 480)
            Divider()
                .padding(.horizontal, 14)
            footer
        }
        .frame(width: 340)
        .background(panelBackground)
        .onReceive(updater.$state) { newState in
            manualUpdateCheckState.handleUpdaterStateChange(newState)
        }
        .onDisappear {
            manualUpdateCheckState.reset()
            feedbackTimer?.cancel()
            feedbackTimer = nil
        }
    }

    /// A3/A6/#8/#21/#8.1: route the main content area to the correct state-specific view.
    /// `.loading` (with retained record/accounts), `.success`, and `.stale` share one
    /// `.populated` structural branch so refreshes never collapse expanded DisclosureGroups.
    @ViewBuilder
    private var mainContent: some View {
        let effectiveAccounts = model.effectiveAccounts
        let skippedAccounts = model.skippedAccountCount
        let showAccounts = shouldShowAccountsSection(
            loadState: model.loadState,
            record: model.record,
            accounts: effectiveAccounts,
            skippedAccountCount: skippedAccounts
        )
        switch mainContentRoute(
            loadState: model.loadState,
            record: model.record,
            accounts: effectiveAccounts
        ) {
        case .loadingPlaceholder:
            ProgressView("Loading usage…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
        case .populated:
            if let rec = model.record {
                if rec.hasLocalStats == false {
                    emptySection
                    if showAccounts {
                        accountsSection(accounts: effectiveAccounts, skippedCount: skippedAccounts)
                    }
                } else {
                    collectionWarningBanner(rec)
                    todaySection(rec)
                    weekSection(rec)
                    totalsSection(rec)
                    modelsSection(rec)
                    providersSection(rec)
                    if showAccounts {
                        accountsSection(accounts: effectiveAccounts, skippedCount: skippedAccounts)
                    }
                    workloadsSection(rec)
                }
            } else if showAccounts {
                accountsSection(accounts: effectiveAccounts, skippedCount: skippedAccounts)
            }
        case .noStores(let diagnostic):
            noStoresSection(diagnostic)
            if showAccounts {
                accountsSection(accounts: effectiveAccounts, skippedCount: skippedAccounts)
            }
        case .unreadable(let diagnostic):
            unreadableSection(diagnostic)
            if showAccounts {
                accountsSection(accounts: effectiveAccounts, skippedCount: skippedAccounts)
            }
        case .unrecognized(let diagnostic):
            unrecognizedSection(diagnostic)
            if showAccounts {
                accountsSection(accounts: effectiveAccounts, skippedCount: skippedAccounts)
            }
        case .failed(let diagnostic):
            failedSection(diagnostic)
            if showAccounts {
                accountsSection(accounts: effectiveAccounts, skippedCount: skippedAccounts)
            }
        case .noData:
            emptySection
            if showAccounts {
                accountsSection(accounts: effectiveAccounts, skippedCount: skippedAccounts)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Image(systemName: "chart.bar.fill")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text("Hermes Agent Usage")
                    .font(.headline)
                Spacer()
                if model.isLoading {
                    ProgressView().controlSize(.small)
                }
            }
            Text(scopeDescription(launchScope: model.launchScope))
                .font(.caption)
                .foregroundStyle(paletteSecondary)
                .help("Bounded collection under this app's effective Hermes home; discovery is local and budgeted, not a complete inventory of the machine.")
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    /// A3: stale banner shows "Showing saved results; update failed"
    private func staleBanner(_ err: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(paletteAccentOrange)
                    .accessibilityHidden(true)
                Text("Showing saved results; update failed")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palettePrimary)
                Spacer()
                Button("Retry") { model.refresh() }
                    .controlSize(.small)
            }
            Text(err)
                .font(.caption2)
                .foregroundStyle(paletteSecondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(paletteAccentOrange.opacity(colorScheme == .dark ? 0.12 : 0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(paletteAccentOrange.opacity(colorScheme == .dark ? 0.28 : 0.25), lineWidth: 0.75)
        )
        .padding(.horizontal, 14)
        .padding(.top, 0)
        .padding(.bottom, 10)
    }

    private var currentUpdateBannerPresentation: UpdateBannerPresentation? {
        let isFailureDismissed: Bool = {
            if case .failed = updater.state {
                return !updater.isUpdateBannerVisible
            }
            return false
        }()
        let versionDisplay = updater.currentVersion?.tagString ?? AppVersion.current.shortVersionDisplay
        return updateBannerPresentation(
            state: updater.state,
            currentVersionDisplay: versionDisplay,
            dismissedForSessionVersion: updater.dismissedForSessionVersion,
            skippedVersion: updater.skippedVersion,
            isFailureDismissed: isFailureDismissed,
            showManualCheckFeedback: manualUpdateCheckState.showsFeedback
        )
    }

    @ViewBuilder
    private func updateBannerCard(_ banner: UpdateBannerPresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch banner.kind {
            case .available:
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(banner.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palettePrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    if let detail = banner.detail {
                        Text(detail)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(paletteSecondary)
                            .lineLimit(1)
                    }
                }
                HStack(spacing: 6) {
                    if let primaryTitle = banner.primaryActionTitle {
                        Button(primaryTitle) {
                            manualUpdateCheckState.reset()
                            updater.installAvailableUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(banner.isPrimaryActionDisabled || updater.isBusy)
                    }
                    if banner.showReleaseNotes {
                        Button("Release Notes") {
                            updater.openReleasePage(updater.availableRelease)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Open release notes on GitHub")
                    }
                    Spacer(minLength: 4)
                    if banner.showLater {
                        Button("Later") {
                            manualUpdateCheckState.reset()
                            updater.dismissForSession()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                        .help("Dismiss update notice until next launch")
                    }
                    if banner.showSkip, let release = updater.availableRelease {
                        Button("Skip") {
                            manualUpdateCheckState.reset()
                            updater.skipVersion(release.version)
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                        .help("Skip \(release.version.tagString) until a newer release is published")
                    }
                }

            case .inProgress, .checking:
                HStack(spacing: 8) {
                    if banner.showProgress {
                        ProgressView()
                            .controlSize(.small)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(banner.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palettePrimary)
                        if let detail = banner.detail {
                            Text(detail)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(paletteSecondary)
                        }
                    }
                    Spacer()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(banner.accessibilityLabel)

            case .upToDate:
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(scopedCopySuccessText)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(banner.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palettePrimary)
                        if let detail = banner.detail {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(paletteSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 4)
                    if banner.showDismiss {
                        Button("Dismiss") {
                            manualUpdateCheckState.reset()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                    }
                }

            case .failed:
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(paletteAccentOrange)
                        .accessibilityHidden(true)
                    Text(banner.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palettePrimary)
                    Spacer()
                }
                if let detail = banner.detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    if let primaryTitle = banner.primaryActionTitle {
                        Button(primaryTitle) {
                            if case .failed(_, let release) = updater.state, release != nil {
                                manualUpdateCheckState.reset()
                                updater.installAvailableUpdate()
                            } else {
                                manualUpdateCheckState.beginManualCheck()
                                updater.checkNow(userInitiated: true)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(banner.isPrimaryActionDisabled || updater.isBusy)
                    }
                    if banner.showReleaseNotes {
                        Button("Open Release Page") {
                            if case .failed(_, let release) = updater.state {
                                updater.openReleasePage(release)
                            } else {
                                updater.openReleasePage(nil)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Spacer(minLength: 4)
                    if banner.showDismiss {
                        Button("Dismiss") {
                            manualUpdateCheckState.reset()
                            updater.dismissForSession()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(banner.kind == .available
                    ? Color.accentColor.opacity(colorScheme == .dark ? 0.12 : 0.08)
                    : subtleInsetFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    banner.kind == .available
                        ? Color.accentColor.opacity(colorScheme == .dark ? 0.30 : 0.24)
                        : cardBorder,
                    lineWidth: 0.75
                )
        )
        .padding(.horizontal, 14)
        .padding(.top, 0)
        .padding(.bottom, 10)
    }

    /// A3: no stores found — friendly empty state
    private func noStoresSection(_ diagnostic: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("No local stores found", systemImage: "questionmark.circle")
                .font(.callout.weight(.semibold))
            Text("Hermes Agent hasn't created any session stores on this Mac yet.")
                .font(.caption)
                .foregroundStyle(paletteSecondary)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text(diagnostic)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(.leading, 4)
            } label: {
                Text("Details")
                    .font(.caption2)
                    .foregroundStyle(paletteTertiary)
            }
            Button("Retry") { model.refresh() }
                .controlSize(.small)
                .padding(.top, 4)
        }
        .padding(.vertical, 12)
    }

    /// A3: stores exist but couldn't be read
    private func unreadableSection(_ diagnostic: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(paletteAccentOrange)
                    .accessibilityHidden(true)
                Text("Couldn't read local usage")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palettePrimary)
            }
            Text("Session stores exist but couldn't be read. This is usually temporary.")
                .font(.caption)
                .foregroundStyle(paletteSecondary)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text(diagnostic)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(.leading, 4)
            } label: {
                Text("Details")
                    .font(.caption2)
                    .foregroundStyle(paletteTertiary)
            }
            Button("Retry") { model.refresh() }
                .controlSize(.small)
                .padding(.top, 4)
        }
        .padding(.vertical, 12)
    }

    /// F1: first-run failure — full diagnostic visible as body text, not hidden
    /// behind a disclosure. The long reason and path must be fully readable at
    /// 340pt without hover, AX, or expanding a Details group.
    private func failedSection(_ diagnostic: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Update failed", systemImage: "exclamationmark.triangle")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.red)
            // F1: diagnostic as visible body text — not truncated, not hidden
            Text(diagnostic)
                .font(.caption)
                .foregroundStyle(paletteSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Button("Retry") { model.refresh() }
                .controlSize(.small)
                .padding(.top, 4)
        }
        .padding(.vertical, 12)
    }

    /// A6: valid JSON but not a valid usage record
    private func unrecognizedSection(_ diagnostic: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(paletteAccentOrange)
                    .accessibilityHidden(true)
                Text("Usage format not recognized")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palettePrimary)
            }
            Text("The collector returned valid JSON, but it doesn't match the expected Hermes usage format.")
                .font(.caption)
                .foregroundStyle(paletteSecondary)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text(diagnostic)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(.leading, 4)
            } label: {
                Text("Details")
                    .font(.caption2)
                    .foregroundStyle(paletteTertiary)
            }
            Button("Retry") { model.refresh() }
                .controlSize(.small)
                .padding(.top, 4)
        }
        .padding(.vertical, 12)
    }

    private var emptySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("No local Hermes usage found", systemImage: "questionmark.circle")
                .font(.callout.weight(.semibold))
            Text("Run a Hermes session on this Mac, then hit Refresh.")
                .font(.caption)
                .foregroundStyle(paletteSecondary)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(emptySectionStorePaths(launchScope: model.launchScope), id: \.self) {
                        Text($0)
                    }
                    Text(emptySectionScopeCaveat(launchScope: model.launchScope))
                }
                .font(.caption2)
                .foregroundStyle(paletteSecondary)
                .padding(.leading, 4)
            } label: {
                Text("Stores being checked")
                    .font(.caption2)
                    .foregroundStyle(paletteTertiary)
            }
        }
        .padding(.vertical, 8)
    }

    /// Single top-level collection status callout for partial-collection and
    /// 64-bit counter saturation warnings (replaces redundant per-section notices).
    @ViewBuilder
    private func collectionWarningBanner(_ rec: UsageRecord) -> some View {
        let warningSummary = classifyCollectionWarnings(rec)
        if warningSummary.bannerText != nil || warningSummary.isSaturated {
            VStack(alignment: .leading, spacing: 4) {
                if let bannerText = warningSummary.bannerText {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(paletteAccentOrange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        Text(bannerText)
                            .font(.caption2)
                            .foregroundStyle(paletteSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if warningSummary.isSaturated {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(paletteAccentOrange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        Text(saturationNoticeText())
                            .font(.caption2)
                            .foregroundStyle(paletteSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(paletteAccentOrange.opacity(colorScheme == .dark ? 0.12 : 0.09))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(paletteAccentOrange.opacity(colorScheme == .dark ? 0.28 : 0.25), lineWidth: 0.75)
            )
        }
    }

    private func todaySection(_ rec: UsageRecord) -> some View {
        _ = model.displayTick
        let dayLabel = (model.accountingDate ?? model.updatedAt).map { dayAgeLabel(updatedAt: $0) } ?? "unknown"
        let tokensCell = todayTokensCellDisplay(rec)
        let tokensLabel = (rec.todayTotalTokens == 1 && rec.todayTokensPartial != true) ? "Token" : "Tokens"
        let promptsLabel = rec.todayPrompts == 1 ? "Prompt" : "Prompts"
        let sessionsLabel = rec.todaySessions == 1 ? "Session" : "Sessions"
        let promptsHelp = rec.todayPrompts.map { "\(tokenCountString($0)) \($0 == 1 ? "prompt" : "prompts")" } ?? "Prompts not observed"
        let sessionsHelp = rec.todaySessions.map { "\(tokenCountString($0)) \($0 == 1 ? "session" : "sessions")" } ?? "Sessions not observed"
        let attribution = dailyAttributionPresentation(rec.details?.dailyAttribution)
        return sectionCard(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Label(todaySectionHeader(dayLabel: dayLabel, attribution: attribution), systemImage: "sun.max")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palettePrimary)
                    .help("Collection timestamp: \(model.updatedAt?.formatted(date: .complete, time: .shortened) ?? "unknown")")
                if let attribution {
                    Text(attribution.subtitle)
                        .font(.caption2)
                        .foregroundStyle(paletteTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(attribution.help)
                }
            }
            HStack(spacing: 8) {
                statCell(label: tokensLabel,
                         value: tokensCell.value,
                         help: tokensCell.help,
                         accessibilityLabel: "Tokens: \(tokensCell.help)")
                statCell(label: promptsLabel,
                         value: rec.todayPrompts.map(String.init) ?? "—",
                         help: promptsHelp,
                         accessibilityLabel: promptsHelp)
                statCell(label: sessionsLabel,
                         value: rec.todaySessions.map(String.init) ?? "—",
                         help: sessionsHelp,
                         accessibilityLabel: sessionsHelp)
            }
            let sortedByModel = sortedTodayModelEntries(rec)
            if !sortedByModel.isEmpty {
                let isPartialToday = rec.todayTokensPartial == true
                let todayDisplayNames = disambiguatedModelNames(sortedByModel.map(\.key).filter { $0 != "other" })
                DisclosureGroup("By model") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(sortedByModel, id: \.key) { entry in
                            let display = todayModelTokensDisplay(tokens: entry.tokens, isPartial: isPartialToday)
                            let rowLabel = entry.key == "other"
                                ? "Other models"
                                : (todayDisplayNames[entry.key] ?? todayModelDisplayLabel(entry.key))
                            HStack {
                                Text(rowLabel)
                                    .font(.caption)
                                    .foregroundStyle(palettePrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(entry.key)
                                Spacer()
                                Text(display.value)
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(paletteSecondary)
                                    .frame(width: 58, alignment: .trailing)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .help(display.help)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(entry.key), \(display.help)")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(paletteSecondary)
            }
        }
    }

    /// F4: one labelled metric per accessibility element. Stacks value over label
    /// visually for uniform tile height and exposes a single AX node with exact speech.
    private func statCell(label: String, value: String, help: String?, accessibilityLabel: String? = nil) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(.headline, design: .rounded).weight(.bold))
                .monospacedDigit()
                .foregroundStyle(palettePrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .font(.caption2)
                .foregroundStyle(paletteSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, minHeight: 42)
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(subtleInsetFill))
        .help(help ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel ?? "\(value) \(label)")
    }

    private func weekSection(_ rec: UsageRecord) -> some View {
        _ = model.displayTick
        let warningSummary = classifyCollectionWarnings(rec)
        let headerTitle = weekSectionHeader(
            days: rec.recentDays,
            isDayStale: model.isDayStale,
            accountingDate: model.accountingDate,
            updatedAt: model.updatedAt
        )
        let attribution = dailyAttributionPresentation(rec.details?.dailyAttribution)
        return sectionCard(spacing: 8) {
            Label(headerTitle, systemImage: "calendar")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palettePrimary)
                .help(attribution?.help ?? "Daily token totals for the recent 7-day window.")
            if let days = rec.recentDays, !days.isEmpty {
                WeekBars(
                    days: days,
                    palettePrimary: palettePrimary,
                    paletteSecondary: paletteSecondary,
                    saturated: warningSummary.isSaturated,
                    todayString: dayParser.string(from: Date())
                )
                if let summary = weekSummary(days: days, saturated: warningSummary.isSaturated) {
                    Rectangle()
                        .fill(hairlineDivider)
                        .frame(height: 0.75)
                    Text(summary.displayText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(paletteSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .help(summary.help)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(summary.accessibilityLabel)
                }
            } else {
                Text("No data")
                    .font(.caption)
                    .foregroundStyle(paletteSecondary)
            }
        }
    }

    /// F6: totals section uses spec-mandated labels — "Collected history" (not
    /// "All-time"), "Reported calls" (not "Calls"), and qualified warnings that
    /// match the expanded disclosure wording.
    private func totalsSection(_ rec: UsageRecord) -> some View {
        let warningSummary = classifyCollectionWarnings(rec)
        let isPartial = warningSummary.isPartialCollection
        let unknownCalls = rec.details?.totals?.unknownCallRows ?? 0
        let reasoning = aggregateReasoning(rec)
        let cache = aggregateCacheSummary(rec)
        let sub = aggregateSubscriptionSplit(rec)
        let hasBreakdownRows = reasoning != nil || cache != nil || sub != nil
        return sectionCard(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Label(isPartial ? "Collected history (partial)" : "Collected history", systemImage: "clock")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palettePrimary)
                    .help(warningSummary.bannerText ?? "Totals from complete local collection on this Mac.")
                if let activity = historyActivitySummary(rec) {
                    Text(activity.text)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(paletteSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(activity.help)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(activity.accessibilityLabel)
                }
            }
            HStack(spacing: 8) {
                let totalsTokens = totalsTokensDisplay(rec)
                totalChip("Tokens", totalsTokens.value, help: totalsTokens.help,
                          accessibilityLabel: "Tokens: \(totalsTokens.help)")
                // F6 + #8.14: "Reported calls" compact display with exact singular/plural help
                let callsDisplay = totalsCallsDisplay(rec)
                totalChip("Reported calls", callsDisplay.value, help: callsDisplay.help,
                          accessibilityLabel: "Reported calls: \(callsDisplay.help)")
                // t_d59ed1ce + #1: qualified (floored) when a contributing provider's cost is
                // unknown — the chip never presents a partial sum as exact or overstates a floor.
                // Surfaces actualUsd as "Actual USD" when estimatedUsd == nil && actualUsd != nil.
                let costChipLabel = totalsCostChipLabel(rec)
                let costChipValue = totalsCostChipText(rec)
                let costChipHelp = totalsCostChipHelp(rec)
                totalChip(costChipLabel, costChipValue, help: costChipHelp,
                          accessibilityLabel: "\(costChipLabel): \(costChipValue), \(costChipHelp)")
            }
            // Grouped breakdown inset sub-card (Total reasoning, Cache, Subscription)
            if hasBreakdownRows {
                VStack(spacing: 0) {
                    if let reasoning {
                        HStack {
                            Text("Total reasoning")
                                .font(.caption2)
                                .foregroundStyle(paletteSecondary)
                            Spacer(minLength: 8)
                            Text(tokenCountString(reasoning))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palettePrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .help("\(tokenCountString(reasoning)) reasoning tokens (aggregate, not per model)")
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Total reasoning \(tokenCountString(reasoning))")
                    }
                    if let cache {
                        if reasoning != nil {
                            Rectangle()
                                .fill(hairlineDivider)
                                .frame(height: 0.75)
                                .padding(.horizontal, 9)
                        }
                        HStack {
                            Text(cache.rowLabel)
                                .font(.caption2)
                                .foregroundStyle(paletteSecondary)
                            Spacer(minLength: 8)
                            Text(cache.displayValue)
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palettePrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .help(cache.help)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(cache.accessibilityLabel)
                    }
                    if let sub {
                        if reasoning != nil || cache != nil {
                            Rectangle()
                                .fill(hairlineDivider)
                                .frame(height: 0.75)
                                .padding(.horizontal, 9)
                        }
                        HStack {
                            Text("Subscription")
                                .font(.caption2)
                                .foregroundStyle(paletteSecondary)
                            Spacer(minLength: 8)
                            Text(sub.displayValue)
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palettePrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .help(sub.help)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(sub.accessibilityLabel)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(subtleInsetFill))
            }
            // F6: qualified call-coverage warning matching the disclosure wording
            if unknownCalls > 0 {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(paletteAccentOrange)
                        .accessibilityHidden(true)
                    Text(formatCallCoverageWarning(unknownCallRows: unknownCalls))
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Estimated, not necessarily billed charges.")
                    .font(.caption2)
                    .foregroundStyle(paletteSecondary)
                if shouldShowCostUnavailableLegend(rec) {
                    Text("— Cost unavailable; not zero")
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                        .accessibilityLabel("Em-dash means cost unavailable; not zero")
                }
            }

            // B3: Accounting evidence disclosure
            if let totals = rec.details?.totals {
                DisclosureGroup("How these costs are known") {
                    VStack(alignment: .leading, spacing: 6) {
                        if let estimated = totals.estimatedUsd {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Recorded estimate (USD): \(totalsCostChipText(rec))")
                                    .font(.caption2.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(palettePrimary)
                                    .help(hasUnknownCostContributor(rec) ? totalsCostChipHelp(rec) : formatRecordedCost(estimated))
                                Text(hasUnknownCostContributor(rec)
                                    ? "Sum of known providers (\(unknownCostContributorPhrase(rec))) — total may be higher."
                                    : "Sum of provider-reported estimates; costs may be unreported by some providers.")
                                    .font(.caption2)
                                    .foregroundStyle(paletteSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Text("Recorded estimate (USD): unavailable")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palettePrimary)
                                .help("Recorded estimate unavailable")
                        }

                        if let actual = totals.actualUsd {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Recorded actual (USD): \(compactCost(actual))")
                                    .font(.caption2.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(palettePrimary)
                                    .help(formatRecordedCost(actual))
                                Text("Sum of provider-reported actual costs; not invoice reconciliation.")
                                    .font(.caption2)
                                    .foregroundStyle(paletteSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if totals.estimatedUsd != nil && totals.actualUsd != nil {
                            HStack(alignment: .top, spacing: 5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(paletteAccentOrange)
                                    .padding(.top, 1)
                                    .accessibilityHidden(true)
                                Text("Estimate and actual are separate facts. Do not sum them.")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(palettePrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if let statusBreakdown = formatRowStatusBreakdown(totals.latestStatusRows) {
                            Rectangle()
                                .fill(hairlineDivider)
                                .frame(height: 0.75)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Row status: \(statusBreakdown)")
                                    .font(.caption2)
                                    .foregroundStyle(paletteSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("Status counts describe observations, not coverage.")
                                    .font(.caption2)
                                    .foregroundStyle(paletteTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        Text(formatCallAvailability(calls: totals.calls, unknownCallRows: totals.unknownCallRows))
                            .font(.caption2)
                            .foregroundStyle(paletteSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(subtleInsetFill))
                    .padding(.top, 4)
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(paletteSecondary)
            }
        }
    }

    private func costHelp(_ n: Double?) -> String {
        guard let n = n else { return "Cost unavailable; not zero — no estimate reported" }
        return "Recorded estimate: \(compactCost(n)); costs may be unreported by some providers"
    }

    // MARK: - B3: Accounting evidence helpers

    private func totalChip(_ label: String, _ value: String, help: String, accessibilityLabel: String? = nil) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(palettePrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .font(.caption2)
                .foregroundStyle(paletteSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: 42)
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(colorScheme == .dark ? 0.14 : 0.10)))
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel ?? "\(label) \(value)")
    }

    private func modelsSection(_ rec: UsageRecord) -> some View {
        let allRows = allSortedModels(rec)
        let rows = showAllModels ? allRows : Array(allRows.prefix(8))
        let total = rec.modelUsage?.count ?? rows.count
        let warningSummary = classifyCollectionWarnings(rec)
        let isSaturated = warningSummary.isSaturated
        let displayNames = disambiguatedModelNames(allRows.map(\.0))
        let toggleDisplay = collapsedModelsToggleDisplay(
            allRows: allRows,
            modelUsage: rec.modelUsage,
            visibleLimit: 8,
            saturated: isSaturated
        )
        return sectionCard(spacing: 0) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    if rows.isEmpty {
                        Text("No model data")
                            .font(.caption)
                            .foregroundStyle(paletteSecondary)
                    } else {
                        ForEach(Array(rows.enumerated()), id: \.element.0) { idx, row in
                            if idx > 0 {
                                Rectangle()
                                    .fill(hairlineDivider)
                                    .frame(height: 0.75)
                            }
                            let (modelName, totalTokens) = row
                            let mu = rec.modelUsage?[modelName]
                            let visibleName = (modelName == "other" && displayNames[modelName] == "other")
                                ? "Other models"
                                : (displayNames[modelName] ?? shortName(modelName))
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(visibleName)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(palettePrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(modelName)
                                    Spacer(minLength: 6)
                                    // A7 + #46 + #5.3: all-nil renders "—"; partial model qualifies total.
                                    Text(modelRowTotalText(recordedTotal: totalTokens, mu: mu))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(palettePrimary)
                                        .lineLimit(1)
                                        .help(modelRowTotalHelp(recordedTotal: totalTokens, mu: mu, saturated: isSaturated))
                                }
                                if let mu = mu {
                                    if mu.hasAnyComponent {
                                        ViewThatFits(in: .horizontal) {
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 8) {
                                                    HStack(spacing: 3) {
                                                        Text("In:")
                                                        Text(modelComponentDisplay(mu.inputTokens, partial: mu.isComponentPartial("inputTokens")))
                                                            .monospacedDigit()
                                                            .lineLimit(1)
                                                    }
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .frame(minWidth: 136, alignment: .leading)
                                                    HStack(spacing: 3) {
                                                        Text("Out:")
                                                        Text(modelComponentDisplay(mu.outputTokens, partial: mu.isComponentPartial("outputTokens")))
                                                            .monospacedDigit()
                                                            .lineLimit(1)
                                                    }
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                                HStack(spacing: 8) {
                                                    HStack(spacing: 3) {
                                                        Text("Cache read:")
                                                        Text(modelComponentDisplay(mu.cacheReadInputTokens, partial: mu.isComponentPartial("cacheReadInputTokens")))
                                                            .monospacedDigit()
                                                            .lineLimit(1)
                                                    }
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .frame(minWidth: 136, alignment: .leading)
                                                    HStack(spacing: 3) {
                                                        Text("Cache write:")
                                                        Text(modelComponentDisplay(mu.cacheCreationInputTokens, partial: mu.isComponentPartial("cacheCreationInputTokens")))
                                                            .monospacedDigit()
                                                            .lineLimit(1)
                                                    }
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                                if let reasoning = mu.reasoningTokens, reasoning > 0 {
                                                    HStack(spacing: 3) {
                                                        Text("Reasoning:")
                                                        Text(modelComponentDisplay(reasoning, partial: mu.isComponentPartial("reasoningTokens")))
                                                            .monospacedDigit()
                                                            .lineLimit(1)
                                                    }
                                                }
                                            }
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 4) {
                                                    Text("In:")
                                                    Text(modelComponentDisplay(mu.inputTokens, partial: mu.isComponentPartial("inputTokens")))
                                                        .monospacedDigit()
                                                        .lineLimit(1)
                                                }
                                                HStack(spacing: 4) {
                                                    Text("Out:")
                                                    Text(modelComponentDisplay(mu.outputTokens, partial: mu.isComponentPartial("outputTokens")))
                                                        .monospacedDigit()
                                                        .lineLimit(1)
                                                }
                                                HStack(spacing: 4) {
                                                    Text("Cache read:")
                                                    Text(modelComponentDisplay(mu.cacheReadInputTokens, partial: mu.isComponentPartial("cacheReadInputTokens")))
                                                        .monospacedDigit()
                                                        .lineLimit(1)
                                                }
                                                HStack(spacing: 4) {
                                                    Text("Cache write:")
                                                    Text(modelComponentDisplay(mu.cacheCreationInputTokens, partial: mu.isComponentPartial("cacheCreationInputTokens")))
                                                        .monospacedDigit()
                                                        .lineLimit(1)
                                                }
                                                if let reasoning = mu.reasoningTokens, reasoning > 0 {
                                                    HStack(spacing: 4) {
                                                        Text("Reasoning:")
                                                        Text(modelComponentDisplay(reasoning, partial: mu.isComponentPartial("reasoningTokens")))
                                                            .monospacedDigit()
                                                            .lineLimit(1)
                                                    }
                                                }
                                            }
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(paletteSecondary)
                                        .help(modelComponentsHelp(mu))
                                    } else if let reasoning = mu.reasoningTokens, reasoning > 0 {
                                        HStack(spacing: 4) {
                                            Text("Reasoning:")
                                            Text(modelComponentDisplay(reasoning, partial: mu.isComponentPartial("reasoningTokens")))
                                                .monospacedDigit()
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.7)
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(paletteSecondary)
                                        .help(modelComponentsHelp(mu))
                                    } else {
                                        Text("Token components not observed")
                                            .font(.caption2)
                                            .foregroundStyle(paletteSecondary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .accessibilityHidden(true)
                                    }
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(
                                mu != nil
                                    ? formatModelAccessibilityLabel(modelName: modelName, mu: mu!, saturated: isSaturated)
                                    : (totalTokens.map { "\(modelName), \(exactTokens($0))" }
                                        ?? "\(modelName), \(isSaturated ? nilTokenHelpText(saturated: true) : "tokens unavailable")")
                            )
                        }
                        if let toggle = toggleDisplay {
                            Button(showAllModels ? "Show fewer" : toggle.label) {
                                showAllModels.toggle()
                            }
                            .buttonStyle(.plain)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.top, 2)
                            .help(showAllModels ? "Show top 8 models" : toggle.help)
                            .accessibilityLabel(showAllModels ? "Show fewer models" : toggle.accessibilityLabel)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                collapsibleSectionHeader(title: "Models", systemImage: "cpu", count: total, scopeTag: "local history")
            }
        }
    }

    private func allSortedModels(_ rec: UsageRecord) -> [(String, Int?)] {
        sortedModelEntries(rec)
    }

    private func providersSection(_ rec: UsageRecord) -> some View {
        let rows = sortedProviders(rec)
        let total = rec.providerUsage?.count ?? rows.count
        let warningSummary = classifyCollectionWarnings(rec)
        let isSaturated = warningSummary.isSaturated
        // Pre-compute both estimated & actual costs with proper nil handling (R3 + #6.12 + #5.8).
        let rowsWithCost = rows.map { providerName, providerUsage in
            let breakdown = resolveProviderCostBreakdown(rec: rec, providerName: providerName, usage: providerUsage)
            return (providerName, providerUsage, breakdown)
        }
        return sectionCard(spacing: 0) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    if rows.isEmpty {
                        Text("No provider data")
                            .font(.caption)
                            .foregroundStyle(paletteSecondary)
                    } else {
                        HStack(spacing: 6) {
                            Text("Provider")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("USD")
                                .frame(width: 64, alignment: .trailing)
                            Text("Tokens")
                                .frame(width: 60, alignment: .trailing)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(paletteTertiary)
                        Rectangle()
                            .fill(hairlineDivider)
                            .frame(height: 0.75)
                        ForEach(Array(rowsWithCost.enumerated()), id: \.element.0) { idx, row in
                            if idx > 0 {
                                Rectangle()
                                    .fill(hairlineDivider)
                                    .frame(height: 0.75)
                            }
                            let (providerName, providerUsage, breakdown) = row
                            let costDisp = providerCostDisplay(
                                estimatedUsd: breakdown.estimatedUsd,
                                actualUsd: breakdown.actualUsd,
                                unknownCostRows: breakdown.unknownCostRows
                            )
                            let tokDisplay = providerTokensDisplay(providerUsage, saturated: isSaturated)
                            let subDisplay = providerSubscriptionDisplay(providerUsage)
                            let tokHelp = subDisplay.map { "\(tokDisplay.help) · \($0.helpSuffix)" } ?? tokDisplay.help
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(providerLabel(providerName))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palettePrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(providerName)
                                Spacer(minLength: 4)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(costDisp.value)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(paletteSecondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                    if let sublabel = costDisp.sublabel {
                                        Text(sublabel)
                                            .font(.caption2)
                                            .foregroundStyle(paletteTertiary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(width: 64, alignment: .trailing)
                                .help(costDisp.help)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(tokDisplay.value)
                                        .font(.caption.monospacedDigit().weight(.medium))
                                        .foregroundStyle(palettePrimary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                    if let sub = subDisplay {
                                        Text(sub.sublabel)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(paletteTertiary)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                    }
                                }
                                .frame(width: 60, alignment: .trailing)
                                .help(tokHelp)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(formatProviderAccessibilitySummary(
                                providerName: providerName,
                                usage: providerUsage,
                                costUsd: breakdown.estimatedUsd,
                                actualUsd: breakdown.actualUsd,
                                unknownCostRows: breakdown.unknownCostRows,
                                saturated: isSaturated
                            ))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                collapsibleSectionHeader(title: "Providers", systemImage: "server.rack", count: total, scopeTag: "local history")
            }
        }
    }

    // MARK: - B6: Account quotas section

    /// B6 + #8 + #9 + #16 + #36 + #5.2: Account quota section showing per-provider quota
    /// windows and/or USD credit. Observes model.displayTick and uses ONE shared
    /// `now` timestamp for visual rows and AX announcements.
    private func accountsSection(accounts: [AccountSnapshot], skippedCount: Int = 0) -> some View {
        _ = model.displayTick
        let now = Date()
        let orderedAccounts = orderedAccountSnapshots(accounts, now: now)
        let freshCount = orderedAccounts.count { isSnapshotFresh($0, now: now) }
        let total = orderedAccounts.count

        return sectionCard(spacing: 0) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    if orderedAccounts.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("No quota snapshot available")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palettePrimary)
                            Text("Account quotas are not yet observed. This does not indicate a plugin install or access issue.")
                                .font(.caption2)
                                .foregroundStyle(paletteSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        if freshCount == 0 {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Quota snapshots expired")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palettePrimary)
                                Text("All observed quotas are past their freshness window (\(Int(accountQuotaTTL / 60)) min). Refresh to re-observe.")
                                    .font(.caption2)
                                    .foregroundStyle(paletteSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Rectangle()
                                .fill(hairlineDivider)
                                .frame(height: 0.75)
                        }
                        ForEach(Array(orderedAccounts.enumerated()), id: \.offset) { idx, snap in
                            if idx > 0 {
                                Rectangle()
                                    .fill(hairlineDivider)
                                    .frame(height: 0.75)
                            }
                            accountSnapshotRow(snap, now: now)
                        }
                    }
                    if let skippedNote = skippedAccountsDiagnosticText(skippedCount) {
                        HStack(alignment: .top, spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(paletteAccentOrange)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(skippedNote)
                                .font(.caption2)
                                .foregroundStyle(paletteSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                collapsibleSectionHeader(title: "Account quotas", systemImage: "checkmark.circle", count: total, scopeTag: "observed windows")
            }
        }
    }

    /// B6 + #9 + #16 + #36 + #8.9: Render a single account snapshot row showing quota
    /// windows and/or USD credit independently when fresh, or an explicit expired state
    /// (never showing stale allowances) when past TTL, using one shared `now` timestamp
    /// for both visual content and AX label.
    private func accountSnapshotRow(_ snap: AccountSnapshot, now: Date) -> some View {
        let isFresh = isSnapshotFresh(snap, now: now)
        let accessDisplay = accountAccessStatusDisplay(snap)
        let hasWindows = !snap.windows.isEmpty
        let hasCredit = (snap.remainingUsd != nil && snap.currency == "USD")
        return VStack(alignment: .leading, spacing: 6) {
            // Provider name, inline plan pill, and access/expired status
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(accountProviderLabel(snap.provider))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palettePrimary)
                    .lineLimit(1)
                if !snap.plan.isEmpty {
                    Text(snap.plan)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(paletteSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(subtleInsetFill))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !isFresh {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.badge.exclamationmark")
                            .font(.caption2)
                            .foregroundStyle(paletteAccentOrange)
                            .accessibilityHidden(true)
                        Text("Expired")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(paletteSecondary)
                    }
                } else if hasAccessRestriction(snap), let accessDisplay {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(paletteAccentOrange)
                            .accessibilityHidden(true)
                        Text(accessDisplay)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(paletteSecondary)
                    }
                } else if let accessDisplay {
                    Text(accessDisplay)
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                }
            }

            // Quota windows AND/OR USD credit (rendered independently per #36; omitted when expired per #8.9)
            if !isFresh {
                Text("Quota snapshot expired — refresh to re-observe.")
                    .font(.caption2)
                    .foregroundStyle(paletteSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if snap.available && (hasWindows || hasCredit) {
                if hasWindows {
                    ForEach(Array(snap.windows.enumerated()), id: \.offset) { _, window in
                        if isWindowResetPassed(window, now: now) {
                            HStack {
                                Text(window.label)
                                    .font(.caption2)
                                    .foregroundStyle(paletteSecondary)
                                Spacer()
                                Text("reset passed — awaiting re-observation")
                                    .font(.caption2)
                                    .foregroundStyle(paletteTertiary)
                            }
                        } else {
                            let clampedRemaining = min(max(window.remainingPercent / 100.0, 0.0), 1.0)
                            let barColor: Color = window.remainingPercent <= 20.0 ? paletteAccentOrange : paletteAccentGreen
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(window.label)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(paletteSecondary)
                                    Spacer()
                                    Text("\(formatPercent(window.remainingPercent)) left")
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(palettePrimary)
                                        .lineLimit(1)
                                    if window.resetAt != nil {
                                        Text(formatResetTime(window.resetAt, now: now))
                                            .font(.caption2)
                                            .foregroundStyle(paletteTertiary)
                                            .frame(minWidth: 48, alignment: .trailing)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                    }
                                }
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule()
                                            .fill(subtleInsetFill)
                                        Capsule()
                                            .fill(barColor)
                                            .frame(width: clampedRemaining > 0 ? max(4, geo.size.width * clampedRemaining) : 0)
                                    }
                                }
                                .frame(height: 4)
                                .accessibilityHidden(true)
                                if window.resetAt == nil {
                                    Text(formatResetTime(window.resetAt, now: now))
                                        .font(.caption2)
                                        .foregroundStyle(paletteTertiary)
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                }
                            }
                        }
                    }
                }
                if let usd = snap.remainingUsd, snap.currency == "USD" {
                    HStack {
                        Text("Remaining credit")
                            .font(.caption2)
                            .foregroundStyle(paletteSecondary)
                        Spacer()
                        Text(compactCost(usd))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(palettePrimary)
                    }
                }
            } else {
                Text("Quota unavailable")
                    .font(.caption2)
                    .foregroundStyle(paletteSecondary)
            }

            // Freshness indicator tucked as muted metadata
            HStack(spacing: 4) {
                Text("Freshness:")
                    .font(.caption2)
                    .foregroundStyle(paletteTertiary)
                Text(snapshotFreshness(snap, now: now))
                    .font(.caption2)
                    .foregroundStyle(paletteTertiary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accountAccessibilityLabel(snap, now: now))
    }

    // MARK: - B2: Workloads section

    /// B2: Workload/task breakdown section.
    /// Ranks collector-generated task labels by collected tokens, with calls and
    /// recorded estimates as secondary columns. Uses collector's labels directly
    /// (ordinary, unknown, other, or explicit task strings) without inferring
    /// profiles, doctors, patients, or scheduling status.
    private func workloadsSection(_ rec: UsageRecord) -> some View {
        let tasks = sortedTaskEntries(rec)
        let total = rec.details?.tasks?.count ?? tasks.count
        let warningSummary = classifyCollectionWarnings(rec)
        let isSaturated = warningSummary.isSaturated

        return sectionCard(spacing: 0) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    if tasks.isEmpty {
                        Text("No workload data")
                            .font(.caption)
                            .foregroundStyle(paletteSecondary)
                    } else {
                        // F3: column headers so values have meaning
                        HStack(spacing: 4) {
                            Text("Task")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("Calls")
                                .frame(width: 44, alignment: .trailing)
                            Text("Tokens")
                                .frame(width: 54, alignment: .trailing)
                            Text("USD")
                                .frame(width: 56, alignment: .trailing)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(paletteTertiary)
                        Rectangle()
                            .fill(hairlineDivider)
                            .frame(height: 0.75)

                        ForEach(Array(tasks.enumerated()), id: \.element.name) { idx, task in
                            if idx > 0 {
                                Rectangle()
                                    .fill(hairlineDivider)
                                    .frame(height: 0.75)
                            }
                            let callsDisplay = workloadCallsDisplay(calls: task.calls, unknownCallRows: task.unknownCallRows)
                            let tokensDisplay = workloadTokensDisplay(tokens: task.tokens, partialTokens: task.partialTokens, saturated: isSaturated)
                            let costDisplay = workloadCostDisplay(task)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                // A8: every compact figure on this row keeps the
                                // exact value reachable via row help text and AX.
                                Text(taskLabel(task.name))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palettePrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(task.name)
                                Spacer(minLength: 4)
                                Text(callsDisplay.value)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(paletteSecondary)
                                    .frame(width: 44, alignment: .trailing)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .help(callsDisplay.help)
                                Text(tokensDisplay.value)
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(palettePrimary)
                                    .frame(width: 54, alignment: .trailing)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .help(tokensDisplay.help)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(costDisplay.value)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(paletteSecondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                    if let sublabel = costDisplay.sublabel {
                                        Text(sublabel)
                                            .font(.caption2)
                                            .foregroundStyle(paletteTertiary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(width: 56, alignment: .trailing)
                                .help(costDisplay.help)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(formatWorkloadAccessibilitySummary(task, saturated: isSaturated))
                        }

                        if hasNilWorkloadCost(rec) {
                            Text("— Cost unavailable; not zero")
                                .font(.caption2)
                                .foregroundStyle(paletteSecondary)
                                .padding(.top, 2)
                                .accessibilityLabel("Em-dash means cost unavailable; not zero")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                collapsibleSectionHeader(title: "Workloads", systemImage: "list.bullet.rectangle", count: total, scopeTag: "local history")
            }
            .help("Task categories recorded by the collector. This is bounded local history, not a complete inventory.")
        }
    }

    private func sortedProviders(_ rec: UsageRecord) -> [(String, ProviderUsage)] {
        sortedProviderEntries(rec)
    }

    private func providerLabel(_ p: String) -> String {
        providerDisplayLabel(p)
    }

    private func shortName(_ model: String) -> String {
        shortModelName(model)
    }

    private var footer: some View {
        // R7: explicitly observe displayTick to re-render time-dependent UI
        let tick = model.displayTick
        let hasFeedback = clipboardCopied || clipboardError != nil
        return AnyView(
        VStack(spacing: 2) {
            // R3: reserved feedback row above the timestamp — no overlay
            if clipboardCopied {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(scopedCopySuccessText)
                        .accessibilityHidden(true)
                    Text("Copied to clipboard")
                        .font(.caption2)
                        .foregroundStyle(paletteSecondary)
                }
                .accessibilityLabel("Copied to clipboard. Usage summary version \(appVersionDescription()).")
            } else if let error = clipboardError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .accessibilityLabel(error)
            }
            HStack(spacing: 8) {
                if !hasFeedback {
                    if let t = model.updatedAt {
                        Text(footerAgeText(t))
                            .font(.caption2)
                            .foregroundStyle(paletteSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .truncationMode(.tail)
                            .help("Last successful update \(t.formatted(date: .complete, time: .standard)) · live local watch (15 min fallback)")
                    } else {
                        Text("Not updated")
                            .font(.caption2)
                            .foregroundStyle(paletteSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Button("Refresh") { model.refresh() }
                    .controlSize(.small)
                    .disabled(model.isLoading)
                    .keyboardShortcut("r", modifiers: .command)
                Menu {
                    // t_c9ec490a: About entry point — the ONLY new surface.
                    // The version path behind it (AppVersion) is the same
                    // single plist read the receipt uses; nothing about the
                    // copied receipt or its announcement changes.
                    Button("About Hermes Usage") {
                        NSApplication.shared.activate(ignoringOtherApps: true)
                        openWindow(id: "about")
                    }
                    Button(updateMenuItemTitle(state: updater.state, skippedVersion: updater.skippedVersion)) {
                        if shouldInstallFromUpdateMenu(state: updater.state, skippedVersion: updater.skippedVersion) {
                            manualUpdateCheckState.reset()
                            updater.installAvailableUpdate()
                        } else {
                            manualUpdateCheckState.beginManualCheck()
                            updater.checkNow(userInitiated: true)
                        }
                    }
                    .disabled(updater.isBusy)
                    Button("Copy usage summary") {
                        // Cancel any pending feedback timer
                        feedbackTimer?.cancel()
                    
                        if let rec = model.record {
                            let receipt = formatUsageReceipt(rec, loadState: model.loadState,
                                                             launchScope: model.launchScope)
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            if pasteboard.setString(receipt, forType: .string) {
                                // Success: clear error, set success, schedule timer
                                clipboardError = nil
                                clipboardCopied = true
                                let timer = DispatchWorkItem {
                                    clipboardCopied = false
                                }
                                feedbackTimer = timer
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timer)
                            } else {
                                // Failure: clear success, set error, schedule timer
                                clipboardCopied = false
                                clipboardError = "Failed to write to clipboard"
                                let timer = DispatchWorkItem {
                                    clipboardError = nil
                                }
                                feedbackTimer = timer
                                DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timer)
                            }
                        } else {
                            // No data: clear success, set error, schedule timer
                            clipboardCopied = false
                            clipboardError = "No usage data to copy"
                            let timer = DispatchWorkItem {
                                clipboardError = nil
                            }
                            feedbackTimer = timer
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timer)
                        }
                    }
                    .disabled(model.record == nil)
                    Button("Quit Hermes Usage", role: .destructive) { NSApplication.shared.terminate(nil) }
                        .keyboardShortcut("q")
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 14))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More (about, updates, copy summary or quit)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .onAppear { _ = tick }  // R7: bind observation
        )
    }

    private func footerAgeText(_ t: Date) -> String {
        // R7: reference displayTick so this re-renders on clock boundaries
        _ = model.displayTick
        if model.isStale {
            return "Last successful update \(relativeAgeFormatter.localizedString(for: t, relativeTo: Date()))"
        }
        if model.isDayStale {
            // R7 + #7: calculate actual days using accountingDate (falling back to updatedAt)
            let dayLabel = dayStaleFooterLabel(snapshotDay: model.accountingDate ?? t)
            return "\(dayLabel) data · \(relativeAgeFormatter.localizedString(for: t, relativeTo: Date()))"
        }
        return "Updated \(relativeAgeFormatter.localizedString(for: t, relativeTo: Date())) · live"
    }
}

/// Overflow-safe model sorter consumed by ContentView and tests (R2 #2 + #5.17).
/// Pins collector's folded `"other"` bucket last, places overflowed models first,
/// then finite counts descending, then unobserved all-nil models last, with
/// deterministic alphabetical tie-breaks.
func sortedModelEntries(_ rec: UsageRecord) -> [(String, Int?)] {
    guard let m = rec.modelUsage else { return [] }
    return m.sorted { lhs, rhs in
        let lOther = lhs.key == "other"
        let rOther = rhs.key == "other"
        if lOther != rOther { return !lOther }
        let lOverflow = lhs.value.didTotalOverflow
        let rOverflow = rhs.value.didTotalOverflow
        if lOverflow != rOverflow { return lOverflow }
        let lHas = lhs.value.hasAnyComponent
        let rHas = rhs.value.hasAnyComponent
        if lHas != rHas { return lHas }
        let lTotal = lhs.value.checkedTotalTokens ?? 0
        let rTotal = rhs.value.checkedTotalTokens ?? 0
        if lTotal != rTotal { return lTotal > rTotal }
        return lhs.key < rhs.key
    }.map { ($0.key, $0.value.checkedTotalTokens) }
}

extension ModelUsage {
    /// Overflow-safe total of observed components (R2 #2). Returns nil if no
    /// components were observed OR if summing observed components overflows Int.
    var checkedTotalTokens: Int? {
        guard hasAnyComponent else { return nil }
        var sum = 0
        for value in [inputTokens, outputTokens, cacheReadInputTokens, cacheCreationInputTokens] {
            guard let v = value else { continue }
            let (next, overflow) = sum.addingReportingOverflow(v)
            if overflow { return nil }
            sum = next
        }
        return sum
    }

    /// True when at least one component was observed, but summing them overflows Int.
    var didTotalOverflow: Bool {
        hasAnyComponent && checkedTotalTokens == nil
    }

    /// Non-trapping compatibility total; saturates at Int.max on overflow.
    /// Production UI and sorting use `checkedTotalTokens` / `didTotalOverflow`.
    var totalTokens: Int {
        if let checked = checkedTotalTokens { return checked }
        return hasAnyComponent ? Int.max : 0
    }

    /// A7: true when any of the four components was actually observed.
    var hasAnyComponent: Bool {
        inputTokens != nil || outputTokens != nil || cacheReadInputTokens != nil || cacheCreationInputTokens != nil
    }

    /// #46: true only when all four token components were observed.
    var hasAllComponents: Bool {
        inputTokens != nil && outputTokens != nil && cacheReadInputTokens != nil && cacheCreationInputTokens != nil
    }

    /// True when both core token components (`inputTokens` and `outputTokens`) were observed.
    /// Optional cache components (`cacheReadInputTokens`, `cacheCreationInputTokens`) are
    /// omitted by providers that do not report prompt caching and do not make a fully
    /// observed input+output total partial.
    var hasCoreComponents: Bool {
        inputTokens != nil && outputTokens != nil
    }

    /// R2 #8: true when a specific component had missing observations in some rows.
    func isComponentPartial(_ key: String) -> Bool {
        partialComponents?.contains(key) == true
    }

    /// R2 #8: true when any component subtotal had missing observations in some rows.
    var hasPartialComponent: Bool {
        !(partialComponents?.isEmpty ?? true)
    }

    /// True when either core token component (`inputTokens` or `outputTokens`) had
    /// missing observations in some rows, excluding optional cache/reasoning components
    /// (aligning with `classifyCollectionWarnings` ignoring `missing_optional_tokens`).
    var hasPartialCoreComponent: Bool {
        isComponentPartial("inputTokens") || isComponentPartial("outputTokens")
    }

    /// #46 + R2 #8: true when at least one component was observed, and either a core
    /// component (`inputTokens` / `outputTokens`) is absent or had partial row coverage.
    /// Missing optional cache/reasoning components alone do NOT taint fully-observed
    /// input+output totals with `≥`.
    var isPartiallyObserved: Bool {
        hasAnyComponent && (!hasCoreComponents || hasPartialCoreComponent)
    }
}

/// A7 + #46 + R2 #2 + R2 #9: visible right-hand total for a model row.
/// All-nil and overflowing sums render "—"; partially observed models qualify
/// the total using downward floor rounding ("≥ ...") so it is a true lower bound.
func modelRowTotalText(recordedTotal: Int?, mu: ModelUsage?) -> String {
    if let mu {
        if !mu.hasAnyComponent || mu.didTotalOverflow { return "—" }
        guard let total = recordedTotal ?? mu.checkedTotalTokens else { return "—" }
        if mu.isPartiallyObserved { return "≥ \(compactTokensFloor(total))" }
        return compactTokens(Double(total))
    }
    guard let total = recordedTotal else { return "—" }
    return compactTokens(Double(total))
}

/// A7 + #46 + R2 #2 + #5.3: hover-help for the right-hand total.
func modelRowTotalHelp(recordedTotal: Int?, mu: ModelUsage?, saturated: Bool = false) -> String {
    if let mu {
        if !mu.hasAnyComponent {
            return saturated ? nilTokenHelpText(saturated: true) : "Token components not observed"
        }
        if mu.didTotalOverflow { return "Total tokens unavailable (count exceeds display limit)" }
        guard let total = recordedTotal ?? mu.checkedTotalTokens else {
            return saturated ? nilTokenHelpText(saturated: true) : "Tokens unavailable"
        }
        if mu.isPartiallyObserved {
            return "At least \(exactTokens(total)) (some token components unavailable)"
        }
        return exactTokens(total)
    }
    guard let total = recordedTotal else {
        return saturated ? nilTokenHelpText(saturated: true) : "Tokens unavailable"
    }
    return exactTokens(total)
}

// MARK: - B4: Token makeup

/// #5.8: Tooltip text for a model row's component breakdown grid, surfacing
/// per-model `reasoningTokens` when observed alongside the component caveat.
func modelComponentsHelp(_ mu: ModelUsage) -> String {
    let base = "Token components: some stores or providers may not record every component (— means unavailable, not zero)"
    if let r = mu.reasoningTokens, r > 0 {
        let rText = modelComponentDisplay(r, partial: mu.isComponentPartial("reasoningTokens"))
        return "Reasoning: \(rText) tokens. \(base)"
    }
    return base
}

/// B4 + #46 + R2 #2 + R2 #8 + #5.3 + #5.8: Build accessibility label for a model row
/// with token components (including additive per-model `reasoningTokens`). Handles
/// overflow without trapping, announces unavailable components explicitly, and marks
/// partial component subtotals.
func formatModelAccessibilityLabel(modelName: String, mu: ModelUsage, reasoning: Int? = nil, saturated: Bool = false) -> String {
    let effectiveReasoning = reasoning ?? mu.reasoningTokens
    guard mu.hasAnyComponent else {
        var absent = saturated
            ? "\(modelName), \(nilTokenHelpText(saturated: true))"
            : "\(modelName), token components not observed"
        if let r = effectiveReasoning, r > 0 {
            absent += ", Reasoning \(modelComponentAccessibilityValue(r, partial: mu.isComponentPartial("reasoningTokens")))"
        }
        return absent
    }
    var label: String
    if let total = mu.checkedTotalTokens {
        if mu.isPartiallyObserved {
            label = "\(modelName), at least \(tokenCountString(total)) total (partial components)"
        } else {
            label = "\(modelName), \(tokenCountString(total)) total"
        }
    } else {
        label = "\(modelName), total tokens unavailable (exceeds display limit)"
    }
    label += ". Input \(modelComponentAccessibilityValue(mu.inputTokens, partial: mu.isComponentPartial("inputTokens"))), Output \(modelComponentAccessibilityValue(mu.outputTokens, partial: mu.isComponentPartial("outputTokens"))), Cache read \(modelComponentAccessibilityValue(mu.cacheReadInputTokens, partial: mu.isComponentPartial("cacheReadInputTokens"))), Cache write \(modelComponentAccessibilityValue(mu.cacheCreationInputTokens, partial: mu.isComponentPartial("cacheCreationInputTokens")))"
    if let r = effectiveReasoning, r > 0 {
        label += ", Reasoning \(modelComponentAccessibilityValue(r, partial: mu.isComponentPartial("reasoningTokens")))"
    }
    return label
}

