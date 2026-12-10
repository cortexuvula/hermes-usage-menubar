import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation

// MARK: - Constants & Configuration

public enum AutoUpdaterDefaults {
    public static let repositoryOwner = "cortexuvula"
    public static let repositoryName = "hermes-usage-menubar"
    public static let latestReleaseAPIURL = URL(
        string: "https://api.github.com/repos/cortexuvula/hermes-usage-menubar/releases/latest"
    )!
    public static let releasesPageURL = URL(
        string: "https://github.com/cortexuvula/hermes-usage-menubar/releases"
    )!
    public static let expectedAssetName = "HermesUsage-notarized-stapled.zip"
    public static let expectedAppName = "HermesUsage.app"
    public static let expectedBundleIdentifier = "ca.andrehugo.hermes-usage"

    public static let metadataTimeoutSeconds: TimeInterval = 15
    public static let downloadTimeoutSeconds: TimeInterval = 120
    public static let maxMetadataBytes: Int = 2 * 1024 * 1024 // 2 MiB
    public static let maxDownloadBytes: Int64 = 50 * 1024 * 1024 // 50 MiB
    public static let maxRedirects: Int = 5

    public static let checkIntervalSeconds: TimeInterval = 86_400 // 24 hours
    public static let schedulerTickIntervalSeconds: TimeInterval = 3_600 // 1 hour

    public static let lastUpdateCheckAtKey = "ca.andrehugo.hermes-usage.lastUpdateCheckAt"
    public static let skippedVersionKey = "ca.andrehugo.hermes-usage.skippedUpdateVersion"

    public static let trustedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "api.github.com",
    ]
}

// MARK: - Semantic Version

/// Strict `MAJOR.MINOR.PATCH` semantic version without prerelease/build suffixes.
/// Accepts optional leading `v` or `V` (e.g. `"v1.3.1"` or `"1.3.1"`).
public struct SemVer: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(_ major: Int, _ minor: Int, _ patch: Int) {
        precondition(major >= 0 && minor >= 0 && patch >= 0, "SemVer components must be non-negative")
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses `"1.3.1"` or `"v1.3.1"` / `"V1.3.1"`.
    /// Rejects prerelease suffixes (`-rc.1`), build metadata (`+build`), leading/trailing
    /// whitespace, leading zeros on multi-digit components (`01`), negative numbers,
    /// non-ASCII digits, or wrong component counts.
    public init?(parsing raw: String) {
        guard !raw.isEmpty else { return nil }

        var slice = Substring(raw)
        if let first = slice.first, first == "v" || first == "V" {
            slice = slice.dropFirst()
        }
        guard !slice.isEmpty else { return nil }

        let parts = slice.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }

        var values: [Int] = []
        values.reserveCapacity(3)

        for part in parts {
            guard !part.isEmpty else { return nil }
            // Disallow leading zeros on multi-digit numeric identifiers (SemVer 2.0.0)
            if part.count > 1 && part.first == "0" {
                return nil
            }
            for scalar in part.unicodeScalars {
                guard scalar.value >= 48 && scalar.value <= 57 else { return nil }
            }
            guard let parsed = Int(part), parsed >= 0 else { return nil }
            values.append(parsed)
        }

        self.major = values[0]
        self.minor = values[1]
        self.patch = values[2]
    }

    public var displayString: String {
        "\(major).\(minor).\(patch)"
    }

    public var tagString: String {
        "v\(major).\(minor).\(patch)"
    }

    public var description: String {
        displayString
    }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

// MARK: - Errors

public enum AutoUpdaterError: Error, LocalizedError, Equatable, Sendable {
    case untrustedURL(String)
    case invalidReleaseVersion(String)
    case missingReleaseAsset(String)
    case invalidDigest(String)
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case tooManyRedirects
    case downloadTooLarge(maxBytes: Int64)
    case digestMismatch(expected: String, actual: String)
    case extractionFailed(String)
    case invalidBundle(String)
    case bundleIdentifierMismatch(expected: String, actual: String?)
    case versionMismatch(expected: SemVer, actual: String?)
    case codeSignatureInvalid(String)
    case gatekeeperRejected(String)
    case missingTeamIdentifier
    case teamIdentifierMismatch(expected: String, actual: String)
    case cannotInstallInPlace(reason: String)
    case installLaunchFailed(String)
    case fileSystemError(String)

    public var errorDescription: String? {
        switch self {
        case .untrustedURL(let detail):
            return "Blocked untrusted update URL: \(detail)"
        case .invalidReleaseVersion(let tag):
            return "Invalid release version tag: \(tag)"
        case .missingReleaseAsset(let name):
            return "Release is missing expected asset \(name)."
        case .invalidDigest(let raw):
            return "Invalid SHA-256 asset digest format: \(raw)"
        case .httpError(let statusCode, let message):
            return "GitHub returned HTTP \(statusCode): \(message)"
        case .invalidResponse(let detail):
            return "Invalid response from update server: \(detail)"
        case .tooManyRedirects:
            return "Too many HTTP redirects while downloading update."
        case .downloadTooLarge(let maxBytes):
            let mib = maxBytes / (1024 * 1024)
            return "Update download exceeded maximum allowed size (\(mib) MiB)."
        case .digestMismatch:
            return "Downloaded update failed SHA-256 integrity verification."
        case .extractionFailed(let detail):
            return "Failed to extract update archive: \(detail)"
        case .invalidBundle(let detail):
            return "Downloaded app bundle is invalid: \(detail)"
        case .bundleIdentifierMismatch(let expected, let actual):
            return "Downloaded app bundle identifier mismatch (expected \(expected), got \(actual ?? "missing"))."
        case .versionMismatch(let expected, let actual):
            return "Downloaded app version mismatch (expected \(expected.displayString), got \(actual ?? "missing"))."
        case .codeSignatureInvalid(let detail):
            return "Downloaded app failed code signature verification: \(detail)"
        case .gatekeeperRejected(let detail):
            return "Downloaded app failed macOS Gatekeeper notarization check: \(detail)"
        case .missingTeamIdentifier:
            return "Downloaded app is missing a Developer ID Team Identifier."
        case .teamIdentifierMismatch(let expected, let actual):
            return "Downloaded app Team Identifier (\(actual)) does not match this app (\(expected))."
        case .cannotInstallInPlace(let reason):
            return reason
        case .installLaunchFailed(let detail):
            return "Failed to start update installer: \(detail)"
        case .fileSystemError(let detail):
            return "Update file system error: \(detail)"
        }
    }
}

// MARK: - Security & Validation Helpers

public enum UpdateSecurity {
    private static let expectedRepoPathPrefix =
        "/\(AutoUpdaterDefaults.repositoryOwner)/\(AutoUpdaterDefaults.repositoryName)/"
    private static let expectedAPIPathPrefix =
        "/repos/\(AutoUpdaterDefaults.repositoryOwner)/\(AutoUpdaterDefaults.repositoryName)/"

    /// Validates a GitHub release page URL string before `URL` normalizes path segments.
    public static func validateReleasePageURLString(_ raw: String) throws -> URL {
        try rejectUnsafeRawURLString(raw)
        guard let url = URL(string: raw) else {
            throw AutoUpdaterError.untrustedURL("malformed URL")
        }
        return try validateReleasePageURL(url)
    }

    /// Validates a GitHub release page URL (must be HTTPS on `github.com` under this repository).
    public static func validateReleasePageURL(_ url: URL) throws -> URL {
        try rejectUnsafeRawURLString(url.absoluteString)
        let components = try validatedHTTPSComponents(for: url)
        guard let host = components.host?.lowercased(), host == "github.com" else {
            throw AutoUpdaterError.untrustedURL("release page host must be github.com")
        }
        try validateSafePath(percentEncodedPath: components.percentEncodedPath, decodedPath: components.path)
        let normalizedPath = components.path
        let repoRootNoSlash = "/\(AutoUpdaterDefaults.repositoryOwner)/\(AutoUpdaterDefaults.repositoryName)"
        guard normalizedPath == repoRootNoSlash || normalizedPath.hasPrefix(expectedRepoPathPrefix) else {
            throw AutoUpdaterError.untrustedURL("release page URL must belong to \(repoRootNoSlash)")
        }
        return url
    }

    /// Validates a download URL string before `URL` normalizes path segments.
    public static func validateDownloadURLString(
        _ raw: String,
        requireRepoScopedPath: Bool = true
    ) throws -> URL {
        try rejectUnsafeRawURLString(raw)
        guard let url = URL(string: raw) else {
            throw AutoUpdaterError.untrustedURL("malformed URL")
        }
        return try validateDownloadURL(url, requireRepoScopedPath: requireRepoScopedPath)
    }

    /// Validates a download URL against the HTTPS + trusted GitHub host allowlist.
    public static func validateDownloadURL(
        _ url: URL,
        requireRepoScopedPath: Bool = false
    ) throws -> URL {
        try rejectUnsafeRawURLString(url.absoluteString)
        let components = try validatedHTTPSComponents(for: url)
        guard let host = components.host?.lowercased(),
              AutoUpdaterDefaults.trustedDownloadHosts.contains(host)
        else {
            throw AutoUpdaterError.untrustedURL("host '\(components.host ?? "")' is not in the trusted allowlist")
        }
        try validateSafePath(percentEncodedPath: components.percentEncodedPath, decodedPath: components.path)
        if requireRepoScopedPath {
            if host == "github.com" {
                guard components.path.hasPrefix(expectedRepoPathPrefix) else {
                    throw AutoUpdaterError.untrustedURL("github.com download path must be scoped to repository")
                }
            } else if host == "api.github.com" {
                guard components.path.hasPrefix(expectedAPIPathPrefix) else {
                    throw AutoUpdaterError.untrustedURL("api.github.com download path must be scoped to repository")
                }
            }
        }
        return url
    }

    /// Parses an optional GitHub asset digest of the form `"sha256:<64 hex chars>"`.
    /// Returns `nil` when `raw == nil`. Throws `.invalidDigest` for any malformed non-nil string.
    public static func parseSHA256Digest(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        guard raw.hasPrefix("sha256:") else {
            throw AutoUpdaterError.invalidDigest(raw)
        }
        let hexPart = String(raw.dropFirst("sha256:".count))
        guard hexPart.count == 64 else {
            throw AutoUpdaterError.invalidDigest(raw)
        }
        for scalar in hexPart.unicodeScalars {
            let v = scalar.value
            let isDigit = (v >= 48 && v <= 57)
            let isUpperHex = (v >= 65 && v <= 70)
            let isLowerHex = (v >= 97 && v <= 102)
            guard isDigit || isUpperHex || isLowerHex else {
                throw AutoUpdaterError.invalidDigest(raw)
            }
        }
        return hexPart.lowercased()
    }

    /// Streams a file on disk through `CryptoKit.SHA256` and returns its lowercase 64-char hex digest.
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw AutoUpdaterError.fileSystemError("Unable to open file for SHA-256 verification: \(error.localizedDescription)")
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 64 * 1024)
            } catch {
                throw AutoUpdaterError.fileSystemError("Unable to read file for SHA-256 verification: \(error.localizedDescription)")
            }
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hexString(from: hasher.finalize())
    }

    /// Verifies that the file at `url` matches `expectedHex` (64 hex characters).
    public static func verifySHA256(fileAt url: URL, expectedHex: String) throws {
        let normalizedExpected = try normalizeHex64(expectedHex)
        let actual = try sha256Hex(ofFileAt: url)
        guard constantTimeEqual(actual, normalizedExpected) else {
            throw AutoUpdaterError.digestMismatch(expected: normalizedExpected, actual: actual)
        }
    }

    static func hexString(from digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func normalizeHex64(_ hex: String) throws -> String {
        guard hex.count == 64 else {
            throw AutoUpdaterError.invalidDigest(hex)
        }
        for scalar in hex.unicodeScalars {
            let v = scalar.value
            let isHex = (v >= 48 && v <= 57) || (v >= 65 && v <= 70) || (v >= 97 && v <= 102)
            guard isHex else {
                throw AutoUpdaterError.invalidDigest(hex)
            }
        }
        return hex.lowercased()
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    /// Creates a private `0700` directory inside `FileManager.default.temporaryDirectory`.
    public static func createPrivateTempDirectory(prefix: String) throws -> URL {
        let baseTemp = FileManager.default.temporaryDirectory
        let dirURL = baseTemp.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw AutoUpdaterError.fileSystemError("Unable to create private temp directory: \(error.localizedDescription)")
        }

        if Darwin.chmod(dirURL.path, 0o700) != 0 {
            let errNo = errno
            try? FileManager.default.removeItem(at: dirURL)
            throw AutoUpdaterError.fileSystemError("Failed to chmod private temp directory (errno \(errNo)).")
        }

        var st = stat()
        guard Darwin.lstat(dirURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              (st.st_mode & 0o777) == 0o700,
              st.st_uid == geteuid()
        else {
            try? FileManager.default.removeItem(at: dirURL)
            throw AutoUpdaterError.fileSystemError("Private temp directory failed ownership/mode verification.")
        }
        return dirURL
    }

    private static func rejectUnsafeRawURLString(_ raw: String) throws {
        guard !raw.isEmpty else {
            throw AutoUpdaterError.untrustedURL("empty URL")
        }
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                throw AutoUpdaterError.untrustedURL("control character in URL")
            }
        }
        // Inspect the path portion before `?` or `#` for raw traversal / backslash tricks
        let withoutFragment = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let beforeQuery = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let lowerBeforeQuery = beforeQuery.lowercased()
        if lowerBeforeQuery.contains("\\")
            || lowerBeforeQuery.contains("%5c")
            || lowerBeforeQuery.contains("%00")
            || lowerBeforeQuery.contains("%2f")
            || lowerBeforeQuery.contains("%2e")
        {
            throw AutoUpdaterError.untrustedURL("forbidden characters or encoded traversal in URL path")
        }
        if let schemeRange = beforeQuery.range(of: "://") {
            let afterScheme = beforeQuery[schemeRange.upperBound...]
            if let slashIdx = afterScheme.firstIndex(of: "/") {
                let rawPath = afterScheme[slashIdx...]
                for segment in rawPath.split(separator: "/", omittingEmptySubsequences: false) {
                    if segment == "." || segment == ".." {
                        throw AutoUpdaterError.untrustedURL("path traversal segment in URL")
                    }
                }
            }
        }
    }

    private static func validatedHTTPSComponents(for url: URL) throws -> URLComponents {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw AutoUpdaterError.untrustedURL("unable to parse URL components")
        }
        guard components.scheme?.lowercased() == "https" else {
            throw AutoUpdaterError.untrustedURL("URL scheme must be https")
        }
        guard components.user == nil && components.password == nil else {
            throw AutoUpdaterError.untrustedURL("URL must not contain embedded credentials")
        }
        if let port = components.port, port != 443 {
            throw AutoUpdaterError.untrustedURL("non-standard HTTPS port \(port) is not allowed")
        }
        guard let host = components.host, !host.isEmpty else {
            throw AutoUpdaterError.untrustedURL("missing host")
        }
        return components
    }

    private static func validateSafePath(percentEncodedPath: String, decodedPath: String) throws {
        guard !decodedPath.isEmpty, decodedPath.hasPrefix("/") else {
            throw AutoUpdaterError.untrustedURL("URL path must be absolute")
        }
        let lowerEncoded = percentEncodedPath.lowercased()
        if lowerEncoded.contains("%2e")
            || lowerEncoded.contains("%2f")
            || lowerEncoded.contains("%5c")
            || lowerEncoded.contains("%00")
            || decodedPath.contains("\\")
            || decodedPath.contains("\0")
        {
            throw AutoUpdaterError.untrustedURL("forbidden path encoding or character")
        }
        for segment in decodedPath.split(separator: "/", omittingEmptySubsequences: false) {
            if segment == "." || segment == ".." {
                throw AutoUpdaterError.untrustedURL("path traversal segment detected")
            }
        }
    }
}

// MARK: - GitHub Release Models

public struct GitHubReleaseAssetPayload: Decodable, Equatable, Sendable {
    public let name: String
    public let browserDownloadURL: String
    public let size: Int64?
    public let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
        case digest
    }

    public init(name: String, browserDownloadURL: String, size: Int64? = nil, digest: String? = nil) {
        self.name = name
        self.browserDownloadURL = browserDownloadURL
        self.size = size
        self.digest = digest
    }
}

public struct GitHubReleasePayload: Decodable, Equatable, Sendable {
    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlURL: String
    public let draft: Bool
    public let prerelease: Bool
    public let publishedAt: String?
    public let assets: [GitHubReleaseAssetPayload]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case draft
        case prerelease
        case publishedAt = "published_at"
        case assets
    }

    public init(
        tagName: String,
        name: String? = nil,
        body: String? = nil,
        htmlURL: String,
        draft: Bool = false,
        prerelease: Bool = false,
        publishedAt: String? = nil,
        assets: [GitHubReleaseAssetPayload]
    ) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.htmlURL = htmlURL
        self.draft = draft
        self.prerelease = prerelease
        self.publishedAt = publishedAt
        self.assets = assets
    }
}

public struct UpdateRelease: Equatable, Hashable, Sendable {
    public let version: SemVer
    public let tagName: String
    public let title: String
    public let releaseNotes: String?
    public let releasePageURL: URL
    public let downloadURL: URL
    public let assetName: String
    public let assetSize: Int64?
    public let expectedSHA256: String?
    public let publishedAt: Date?

    public init(
        version: SemVer,
        tagName: String,
        title: String,
        releaseNotes: String? = nil,
        releasePageURL: URL,
        downloadURL: URL,
        assetName: String = AutoUpdaterDefaults.expectedAssetName,
        assetSize: Int64? = nil,
        expectedSHA256: String? = nil,
        publishedAt: Date? = nil
    ) {
        self.version = version
        self.tagName = tagName
        self.title = title
        self.releaseNotes = releaseNotes
        self.releasePageURL = releasePageURL
        self.downloadURL = downloadURL
        self.assetName = assetName
        self.assetSize = assetSize
        self.expectedSHA256 = expectedSHA256
        self.publishedAt = publishedAt
    }

    /// Decodes a GitHub `/releases/latest` JSON payload into a validated `UpdateRelease`.
    /// Returns `nil` if the release is a draft or prerelease.
    public static func parse(fromJSON data: Data) throws -> UpdateRelease? {
        let payload: GitHubReleasePayload
        do {
            payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        } catch {
            throw AutoUpdaterError.invalidResponse("Failed to decode release JSON: \(error.localizedDescription)")
        }
        return try parse(from: payload)
    }

    /// Validates a decoded `GitHubReleasePayload` into an `UpdateRelease`.
    /// Returns `nil` if `draft == true` or `prerelease == true`.
    public static func parse(from payload: GitHubReleasePayload) throws -> UpdateRelease? {
        if payload.draft || payload.prerelease {
            return nil
        }

        guard let version = SemVer(parsing: payload.tagName) else {
            throw AutoUpdaterError.invalidReleaseVersion(payload.tagName)
        }

        let releasePageURL = try UpdateSecurity.validateReleasePageURLString(payload.htmlURL)

        guard let asset = payload.assets.first(where: { $0.name == AutoUpdaterDefaults.expectedAssetName }) else {
            throw AutoUpdaterError.missingReleaseAsset(AutoUpdaterDefaults.expectedAssetName)
        }

        if let size = asset.size, size > AutoUpdaterDefaults.maxDownloadBytes {
            throw AutoUpdaterError.downloadTooLarge(maxBytes: AutoUpdaterDefaults.maxDownloadBytes)
        }

        let downloadURL = try UpdateSecurity.validateDownloadURLString(
            asset.browserDownloadURL,
            requireRepoScopedPath: true
        )
        let expectedSHA256 = try UpdateSecurity.parseSHA256Digest(asset.digest)

        let publishedDate: Date? = payload.publishedAt.flatMap { raw in
            let formatterWithFractional = ISO8601DateFormatter()
            formatterWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatterWithFractional.date(from: raw) {
                return date
            }
            let formatterBasic = ISO8601DateFormatter()
            formatterBasic.formatOptions = [.withInternetDateTime]
            return formatterBasic.date(from: raw)
        }

        let trimmedTitle = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (trimmedTitle?.isEmpty == false) ? trimmedTitle! : version.tagString

        return UpdateRelease(
            version: version,
            tagName: payload.tagName,
            title: resolvedTitle,
            releaseNotes: payload.body,
            releasePageURL: releasePageURL,
            downloadURL: downloadURL,
            assetName: asset.name,
            assetSize: asset.size,
            expectedSHA256: expectedSHA256,
            publishedAt: publishedDate
        )
    }
}

// MARK: - Transport Protocol & Live URLSession Client

public protocol UpdateTransport: Sendable {
    func fetchLatestRelease(userAgentVersion: String) async throws -> UpdateRelease?
    func downloadAsset(
        from url: URL,
        expectedSHA256: String?,
        userAgentVersion: String,
        destinationDirectory: URL
    ) async throws -> URL
}

public final class URLSessionUpdateTransport: UpdateTransport, Sendable {
    public let endpointURL: URL
    public let metadataTimeout: TimeInterval
    public let downloadTimeout: TimeInterval
    public let maxDownloadBytes: Int64

    public init(
        endpointURL: URL = AutoUpdaterDefaults.latestReleaseAPIURL,
        metadataTimeout: TimeInterval = AutoUpdaterDefaults.metadataTimeoutSeconds,
        downloadTimeout: TimeInterval = AutoUpdaterDefaults.downloadTimeoutSeconds,
        maxDownloadBytes: Int64 = AutoUpdaterDefaults.maxDownloadBytes
    ) {
        self.endpointURL = endpointURL
        self.metadataTimeout = metadataTimeout
        self.downloadTimeout = downloadTimeout
        self.maxDownloadBytes = maxDownloadBytes
    }

    public func fetchLatestRelease(userAgentVersion: String) async throws -> UpdateRelease? {
        let validatedEndpoint = try UpdateSecurity.validateDownloadURL(
            endpointURL,
            requireRepoScopedPath: true
        )

        var request = URLRequest(url: validatedEndpoint, timeoutInterval: metadataTimeout)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("HermesUsage/\(userAgentVersion)", forHTTPHeaderField: "User-Agent")

        let config = Self.makeEphemeralConfiguration(timeout: metadataTimeout)
        let delegate = SafeMetadataSessionDelegate(maxBytes: AutoUpdaterDefaults.maxMetadataBytes)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        let (data, httpResponse) = try await delegate.perform(request: request, session: session)

        switch httpResponse.statusCode {
        case 200...299:
            return try UpdateRelease.parse(fromJSON: data)
        case 404:
            // No published release exists yet on GitHub.
            return nil
        case 403, 429:
            throw AutoUpdaterError.httpError(
                statusCode: httpResponse.statusCode,
                message: "GitHub API rate limit exceeded; try again later."
            )
        default:
            throw AutoUpdaterError.httpError(
                statusCode: httpResponse.statusCode,
                message: HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            )
        }
    }

    public func downloadAsset(
        from url: URL,
        expectedSHA256: String?,
        userAgentVersion: String,
        destinationDirectory: URL
    ) async throws -> URL {
        let validatedURL = try UpdateSecurity.validateDownloadURL(url, requireRepoScopedPath: true)
        let normalizedExpectedSHA256: String?
        if let expectedSHA256 {
            normalizedExpectedSHA256 = try UpdateSecurity.normalizeHex64(expectedSHA256)
        } else {
            normalizedExpectedSHA256 = nil
        }

        var request = URLRequest(url: validatedURL, timeoutInterval: downloadTimeout)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue("HermesUsage/\(userAgentVersion)", forHTTPHeaderField: "User-Agent")

        let destinationURL = destinationDirectory.appendingPathComponent(
            AutoUpdaterDefaults.expectedAssetName,
            isDirectory: false
        )

        let config = Self.makeEphemeralConfiguration(timeout: downloadTimeout)
        let delegate = StreamingDownloadSessionDelegate(
            destinationURL: destinationURL,
            maxBytes: maxDownloadBytes,
            expectedSHA256: normalizedExpectedSHA256
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        return try await delegate.perform(request: request, session: session)
    }

    private static func makeEphemeralConfiguration(timeout: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        return config
    }
}

/// Validates every HTTP redirect against `UpdateSecurity.validateDownloadURL` and enforces a strict byte cap.
private final class SafeMetadataSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var redirectCount = 0
    private var buffer = Data()
    private var httpResponse: HTTPURLResponse?
    private var storedError: Error?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private weak var activeTask: URLSessionDataTask?
    private var activeSession: URLSession?
    private var finished = false
    private var cancelled = false

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func perform(request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if cancelled || Task.isCancelled {
                    finished = true
                    lock.unlock()
                    session.invalidateAndCancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.continuation = cont
                self.activeSession = session
                let task = session.dataTask(with: request)
                self.activeTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            cancelled = true
            let task = activeTask
            lock.unlock()
            task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let count = redirectCount
        lock.unlock()

        if count > AutoUpdaterDefaults.maxRedirects {
            fail(AutoUpdaterError.tooManyRedirects, task: task)
            completionHandler(nil)
            return
        }
        guard let nextURL = request.url else {
            fail(AutoUpdaterError.untrustedURL("redirect missing URL"), task: task)
            completionHandler(nil)
            return
        }
        do {
            _ = try UpdateSecurity.validateDownloadURL(nextURL, requireRepoScopedPath: true)
            completionHandler(request)
        } catch {
            fail(error, task: task)
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            fail(AutoUpdaterError.invalidResponse("expected HTTP response"), task: dataTask)
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(maxBytes) {
            fail(AutoUpdaterError.invalidResponse("metadata response exceeded size cap"), task: dataTask)
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.httpResponse = http
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if buffer.count + data.count > maxBytes {
            lock.unlock()
            fail(AutoUpdaterError.invalidResponse("metadata response exceeded size cap"), task: dataTask)
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let customError = storedError
        let wasCancelled = cancelled
        let response = httpResponse
        let data = buffer
        let sess = activeSession
        activeSession = nil
        lock.unlock()

        sess?.finishTasksAndInvalidate()

        if let customError {
            cont?.resume(throwing: customError)
        } else if wasCancelled {
            cont?.resume(throwing: CancellationError())
        } else if let error {
            cont?.resume(throwing: error)
        } else if let response {
            cont?.resume(returning: (data, response))
        } else {
            cont?.resume(throwing: AutoUpdaterError.invalidResponse("missing HTTP response"))
        }
    }

    private func fail(_ error: Error, task: URLSessionTask) {
        lock.lock()
        if storedError == nil {
            storedError = error
        }
        lock.unlock()
        task.cancel()
    }
}

/// Streams a release zip directly to disk with redirect validation, strict byte limit enforcement,
/// and incremental `CryptoKit.SHA256` verification.
private final class StreamingDownloadSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let maxBytes: Int64
    private let expectedSHA256: String?

    private let lock = NSLock()
    private var redirectCount = 0
    private var bytesWritten: Int64 = 0
    private var fileHandle: FileHandle?
    private var hasher = SHA256()
    private var httpResponse: HTTPURLResponse?
    private var storedError: Error?
    private var continuation: CheckedContinuation<URL, Error>?
    private weak var activeTask: URLSessionDataTask?
    private var activeSession: URLSession?
    private var finished = false
    private var cancelled = false

    init(destinationURL: URL, maxBytes: Int64, expectedSHA256: String?) {
        self.destinationURL = destinationURL
        self.maxBytes = maxBytes
        self.expectedSHA256 = expectedSHA256
    }

    func perform(request: URLRequest, session: URLSession) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if cancelled || Task.isCancelled {
                    finished = true
                    lock.unlock()
                    session.invalidateAndCancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.continuation = cont
                self.activeSession = session
                let task = session.dataTask(with: request)
                self.activeTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            cancelled = true
            let task = activeTask
            lock.unlock()
            task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let count = redirectCount
        lock.unlock()

        if count > AutoUpdaterDefaults.maxRedirects {
            fail(AutoUpdaterError.tooManyRedirects, task: task)
            completionHandler(nil)
            return
        }
        guard let nextURL = request.url else {
            fail(AutoUpdaterError.untrustedURL("redirect missing URL"), task: task)
            completionHandler(nil)
            return
        }
        do {
            _ = try UpdateSecurity.validateDownloadURL(nextURL, requireRepoScopedPath: true)
            completionHandler(request)
        } catch {
            fail(error, task: task)
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            fail(AutoUpdaterError.invalidResponse("expected HTTP response"), task: dataTask)
            completionHandler(.cancel)
            return
        }

        guard (200...299).contains(http.statusCode) else {
            fail(
                AutoUpdaterError.httpError(
                    statusCode: http.statusCode,
                    message: HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                ),
                task: dataTask
            )
            completionHandler(.cancel)
            return
        }

        if response.expectedContentLength > maxBytes {
            fail(AutoUpdaterError.downloadTooLarge(maxBytes: maxBytes), task: dataTask)
            completionHandler(.cancel)
            return
        }

        let created = FileManager.default.createFile(
            atPath: destinationURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            fail(AutoUpdaterError.fileSystemError("Unable to create download file."), task: dataTask)
            completionHandler(.cancel)
            return
        }

        do {
            let handle = try FileHandle(forWritingTo: destinationURL)
            lock.lock()
            self.httpResponse = http
            self.fileHandle = handle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            fail(AutoUpdaterError.fileSystemError("Unable to open download file: \(error.localizedDescription)"), task: dataTask)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard storedError == nil, let handle = fileHandle else {
            lock.unlock()
            return
        }
        let nextTotal = bytesWritten + Int64(data.count)
        if nextTotal > maxBytes {
            lock.unlock()
            fail(AutoUpdaterError.downloadTooLarge(maxBytes: maxBytes), task: dataTask)
            return
        }
        do {
            try handle.write(contentsOf: data)
            hasher.update(data: data)
            bytesWritten = nextTotal
            lock.unlock()
        } catch {
            lock.unlock()
            fail(AutoUpdaterError.fileSystemError("Failed writing download chunk: \(error.localizedDescription)"), task: dataTask)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let customError = storedError
        let wasCancelled = cancelled
        let handle = fileHandle
        fileHandle = nil
        let totalBytes = bytesWritten
        let digest = hasher.finalize()
        let response = httpResponse
        let sess = activeSession
        activeSession = nil
        lock.unlock()

        try? handle?.close()
        sess?.finishTasksAndInvalidate()

        if let customError {
            try? FileManager.default.removeItem(at: destinationURL)
            cont?.resume(throwing: customError)
            return
        }
        if wasCancelled {
            try? FileManager.default.removeItem(at: destinationURL)
            cont?.resume(throwing: CancellationError())
            return
        }
        if let error {
            try? FileManager.default.removeItem(at: destinationURL)
            cont?.resume(throwing: error)
            return
        }
        guard response != nil else {
            try? FileManager.default.removeItem(at: destinationURL)
            cont?.resume(throwing: AutoUpdaterError.invalidResponse("missing HTTP response"))
            return
        }
        guard totalBytes > 0 else {
            try? FileManager.default.removeItem(at: destinationURL)
            cont?.resume(throwing: AutoUpdaterError.invalidResponse("downloaded update archive is empty"))
            return
        }

        if let expectedSHA256 {
            let actual = UpdateSecurity.hexString(from: digest)
            guard UpdateSecurity.constantTimeEqual(actual, expectedSHA256) else {
                try? FileManager.default.removeItem(at: destinationURL)
                cont?.resume(throwing: AutoUpdaterError.digestMismatch(expected: expectedSHA256, actual: actual))
                return
            }
        }

        cont?.resume(returning: destinationURL)
    }

    private func fail(_ error: Error, task: URLSessionTask) {
        lock.lock()
        if storedError == nil {
            storedError = error
        }
        lock.unlock()
        task.cancel()
    }
}

// MARK: - Subprocess Execution Helper (Deadlock-Safe)

private struct SubprocessResult: Sendable {
    let terminationStatus: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
}

private enum SubprocessRunner {
    static let maxCapturedBytes = 512 * 1024

    static func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval = 60
    ) async throws -> SubprocessResult {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                process.standardInput = FileHandle.nullDevice

                let group = DispatchGroup()
                let outBox = LockedDataBox(cap: maxCapturedBytes)
                let errBox = LockedDataBox(cap: maxCapturedBytes)

                do {
                    try process.run()
                } catch {
                    cont.resume(throwing: AutoUpdaterError.fileSystemError(
                        "Failed to launch \(executablePath): \(error.localizedDescription)"
                    ))
                    return
                }

                // Close parent write ends immediately so EOF is observed cleanly.
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()

                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    readAll(from: outPipe.fileHandleForReading, into: outBox)
                }

                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    readAll(from: errPipe.fileHandleForReading, into: errBox)
                }

                let timeoutFlag = LockedBoolBox()
                let timeoutWork = DispatchWorkItem {
                    if process.isRunning {
                        timeoutFlag.setTrue()
                        process.terminate()
                        Thread.sleep(forTimeInterval: 0.25)
                        if process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                        }
                    }
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + timeout,
                    execute: timeoutWork
                )

                process.waitUntilExit()
                timeoutWork.cancel()
                let didTimeout = timeoutFlag.value

                group.wait()

                let stdoutStr = String(data: outBox.snapshot(), encoding: .utf8) ?? ""
                let stderrStr = String(data: errBox.snapshot(), encoding: .utf8) ?? ""

                cont.resume(returning: SubprocessResult(
                    terminationStatus: process.terminationStatus,
                    stdout: stdoutStr,
                    stderr: stderrStr,
                    timedOut: didTimeout
                ))
            }
        }
    }

    private static func readAll(from handle: FileHandle, into box: LockedDataBox) {
        defer { try? handle.close() }
        while true {
            guard let chunk = try? handle.read(upToCount: 16 * 1024), !chunk.isEmpty else {
                break
            }
            box.append(chunk)
        }
    }
}

private final class LockedBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func setTrue() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        let v = flag
        lock.unlock()
        return v
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private let cap: Int
    private var data = Data()

    init(cap: Int) {
        self.cap = cap
    }

    func append(_ chunk: Data) {
        lock.lock()
        if data.count < cap {
            let remaining = cap - data.count
            data.append(chunk.prefix(remaining))
        }
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        let copy = data
        lock.unlock()
        return copy
    }
}

// MARK: - Verification Gate

public struct VerifiedUpdate: Equatable, Sendable {
    public let stagingRootURL: URL
    public let extractedAppURL: URL
    public let version: SemVer
    public let bundleIdentifier: String
    public let teamIdentifier: String

    public init(
        stagingRootURL: URL,
        extractedAppURL: URL,
        version: SemVer,
        bundleIdentifier: String,
        teamIdentifier: String
    ) {
        self.stagingRootURL = stagingRootURL
        self.extractedAppURL = extractedAppURL
        self.version = version
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
    }
}

public protocol UpdateVerifier: Sendable {
    func verify(
        zipURL: URL,
        expectedRelease: UpdateRelease,
        runningAppURL: URL
    ) async throws -> VerifiedUpdate
}

public struct InspectedAppBundle: Equatable, Sendable {
    public let extractedAppURL: URL
    public let bundleIdentifier: String
    public let version: SemVer
}

public final class LiveUpdateVerifier: UpdateVerifier, Sendable {
    public let expectedAppName: String
    public let expectedBundleIdentifier: String

    public init(
        expectedAppName: String = AutoUpdaterDefaults.expectedAppName,
        expectedBundleIdentifier: String = AutoUpdaterDefaults.expectedBundleIdentifier
    ) {
        self.expectedAppName = expectedAppName
        self.expectedBundleIdentifier = expectedBundleIdentifier
    }

    public func verify(
        zipURL: URL,
        expectedRelease: UpdateRelease,
        runningAppURL: URL
    ) async throws -> VerifiedUpdate {
        let stagingRoot = try UpdateSecurity.createPrivateTempDirectory(prefix: "hermes-usage-stage")
        do {
            // 1. Extract zip with /usr/bin/ditto -x -k <zip> <stagingRoot>
            let extractResult = try await SubprocessRunner.run(
                executablePath: "/usr/bin/ditto",
                arguments: ["-x", "-k", zipURL.path, stagingRoot.path],
                timeout: 60
            )
            guard !extractResult.timedOut, extractResult.terminationStatus == 0 else {
                let detail = Self.combinedOutput(extractResult)
                throw AutoUpdaterError.extractionFailed(detail.isEmpty ? "ditto exited \(extractResult.terminationStatus)" : detail)
            }

            // 2. Inspect extracted .app bundle structure, symlink safety, bundle ID, and version
            let inspected = try inspectExtractedBundle(
                in: stagingRoot,
                expectedVersion: expectedRelease.version
            )

            // 3. Strict deep code signature verification
            let codesignResult = try await SubprocessRunner.run(
                executablePath: "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", inspected.extractedAppURL.path],
                timeout: 30
            )
            guard !codesignResult.timedOut, codesignResult.terminationStatus == 0 else {
                let detail = Self.combinedOutput(codesignResult)
                throw AutoUpdaterError.codeSignatureInvalid(detail.isEmpty ? "codesign exited \(codesignResult.terminationStatus)" : detail)
            }

            // 4. Gatekeeper / notarization acceptance verification
            let spctlResult = try await SubprocessRunner.run(
                executablePath: "/usr/sbin/spctl",
                arguments: ["-a", "-vv", "-t", "exec", inspected.extractedAppURL.path],
                timeout: 30
            )
            guard !spctlResult.timedOut, spctlResult.terminationStatus == 0 else {
                let detail = Self.combinedOutput(spctlResult)
                throw AutoUpdaterError.gatekeeperRejected(detail.isEmpty ? "spctl exited \(spctlResult.terminationStatus)" : detail)
            }

            // 5. Team ID extraction and pinning against the currently running app
            let extractedTeamID = try await readTeamIdentifier(ofAppAt: inspected.extractedAppURL)
            let runningTeamID = try await readTeamIdentifierIfApp(at: runningAppURL)
            let verifiedTeamID = try Self.verifyTeamIdentifierPinning(
                extractedTeamID: extractedTeamID,
                runningTeamID: runningTeamID
            )

            return VerifiedUpdate(
                stagingRootURL: stagingRoot,
                extractedAppURL: inspected.extractedAppURL,
                version: inspected.version,
                bundleIdentifier: inspected.bundleIdentifier,
                teamIdentifier: verifiedTeamID
            )
        } catch {
            try? FileManager.default.removeItem(at: stagingRoot)
            throw error
        }
    }

    /// Extracts a zip with `/usr/bin/ditto` into a staging directory and inspects the bundle
    /// structure, `CFBundleIdentifier`, and `CFBundleShortVersionString` (without running
    /// codesign/spctl). Exposed so unit tests can exercise real zip extraction + plist checks.
    public func extractAndInspectBundle(
        zipURL: URL,
        expectedVersion: SemVer,
        stagingRoot: URL
    ) async throws -> InspectedAppBundle {
        let extractResult = try await SubprocessRunner.run(
            executablePath: "/usr/bin/ditto",
            arguments: ["-x", "-k", zipURL.path, stagingRoot.path],
            timeout: 60
        )
        guard !extractResult.timedOut, extractResult.terminationStatus == 0 else {
            let detail = Self.combinedOutput(extractResult)
            throw AutoUpdaterError.extractionFailed(detail.isEmpty ? "ditto exited \(extractResult.terminationStatus)" : detail)
        }
        return try inspectExtractedBundle(in: stagingRoot, expectedVersion: expectedVersion)
    }

    /// Validates `<stagingRoot>/HermesUsage.app` as a real directory (not a symlink),
    /// verifies `Contents` and `Contents/Info.plist` are not symlinks escaping the bundle,
    /// and validates `CFBundleIdentifier` and `CFBundleShortVersionString`.
    public func inspectExtractedBundle(
        in stagingRoot: URL,
        expectedVersion: SemVer
    ) throws -> InspectedAppBundle {
        let appURL = stagingRoot.appendingPathComponent(expectedAppName, isDirectory: true)
        var appStat = stat()
        guard Darwin.lstat(appURL.path, &appStat) == 0 else {
            throw AutoUpdaterError.invalidBundle("Archive does not contain \(expectedAppName).")
        }
        if (appStat.st_mode & S_IFMT) == S_IFLNK {
            throw AutoUpdaterError.invalidBundle("\(expectedAppName) must be a real directory, not a symbolic link.")
        }
        guard (appStat.st_mode & S_IFMT) == S_IFDIR else {
            throw AutoUpdaterError.invalidBundle("\(expectedAppName) is not a directory.")
        }

        // Confirm canonical app path stays inside canonical staging root
        let canonicalStaging = stagingRoot.resolvingSymlinksInPath().path
        let canonicalApp = appURL.resolvingSymlinksInPath().path
        let requiredPrefix = canonicalStaging.hasSuffix("/") ? canonicalStaging : canonicalStaging + "/"
        guard canonicalApp.hasPrefix(requiredPrefix) else {
            throw AutoUpdaterError.invalidBundle("Extracted app path escaped staging directory.")
        }

        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        var contentsStat = stat()
        guard Darwin.lstat(contentsURL.path, &contentsStat) == 0,
              (contentsStat.st_mode & S_IFMT) == S_IFDIR
        else {
            throw AutoUpdaterError.invalidBundle("\(expectedAppName)/Contents is missing or invalid.")
        }

        let infoPlistURL = contentsURL.appendingPathComponent("Info.plist", isDirectory: false)
        var plistStat = stat()
        guard Darwin.lstat(infoPlistURL.path, &plistStat) == 0,
              (plistStat.st_mode & S_IFMT) == S_IFREG
        else {
            throw AutoUpdaterError.invalidBundle("\(expectedAppName)/Contents/Info.plist is missing or not a regular file.")
        }

        let plistData: Data
        do {
            plistData = try Data(contentsOf: infoPlistURL)
        } catch {
            throw AutoUpdaterError.invalidBundle("Unable to read Info.plist: \(error.localizedDescription)")
        }

        let plistObject: Any
        do {
            plistObject = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
        } catch {
            throw AutoUpdaterError.invalidBundle("Malformed Info.plist: \(error.localizedDescription)")
        }

        guard let dict = plistObject as? [String: Any] else {
            throw AutoUpdaterError.invalidBundle("Info.plist root is not a dictionary.")
        }

        let actualBundleID = dict["CFBundleIdentifier"] as? String
        guard actualBundleID == expectedBundleIdentifier else {
            throw AutoUpdaterError.bundleIdentifierMismatch(
                expected: expectedBundleIdentifier,
                actual: actualBundleID
            )
        }

        let rawShortVersion = dict["CFBundleShortVersionString"] as? String
        guard let rawShortVersion,
              let parsedVersion = SemVer(parsing: rawShortVersion),
              parsedVersion == expectedVersion
        else {
            throw AutoUpdaterError.versionMismatch(
                expected: expectedVersion,
                actual: rawShortVersion
            )
        }

        return InspectedAppBundle(
            extractedAppURL: appURL,
            bundleIdentifier: expectedBundleIdentifier,
            version: parsedVersion
        )
    }

    /// Enforces Team ID presence on the downloaded app and strict pinning against the
    /// currently running signed app (when the running app has a real Team ID).
    public static func verifyTeamIdentifierPinning(
        extractedTeamID: String?,
        runningTeamID: String?
    ) throws -> String {
        guard let extractedTeamID, !extractedTeamID.isEmpty else {
            throw AutoUpdaterError.missingTeamIdentifier
        }
        if let runningTeamID, !runningTeamID.isEmpty {
            guard extractedTeamID == runningTeamID else {
                throw AutoUpdaterError.teamIdentifierMismatch(
                    expected: runningTeamID,
                    actual: extractedTeamID
                )
            }
        }
        return extractedTeamID
    }

    /// Parses `TeamIdentifier=<TEAM_ID>` from `codesign -dvv` output.
    /// Returns `nil` if absent, empty, or `"not set"`.
    public static func parseTeamIdentifier(fromCodesignOutput output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("TeamIdentifier=") else { continue }
            let value = String(line.dropFirst("TeamIdentifier=".count))
                .trimmingCharacters(in: .whitespaces)
            if value.isEmpty || value.lowercased() == "not set" {
                return nil
            }
            return value
        }
        return nil
    }

    private func readTeamIdentifier(ofAppAt appURL: URL) async throws -> String? {
        let result = try await SubprocessRunner.run(
            executablePath: "/usr/bin/codesign",
            arguments: ["-dvv", appURL.path],
            timeout: 20
        )
        guard !result.timedOut, result.terminationStatus == 0 else {
            return nil
        }
        return Self.parseTeamIdentifier(fromCodesignOutput: Self.combinedOutput(result))
    }

    private func readTeamIdentifierIfApp(at bundleURL: URL) async throws -> String? {
        guard bundleURL.isFileURL, bundleURL.pathExtension == "app" else {
            return nil
        }
        var st = stat()
        guard Darwin.lstat(bundleURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR
        else {
            return nil
        }
        return try await readTeamIdentifier(ofAppAt: bundleURL)
    }

    private static func combinedOutput(_ result: SubprocessResult) -> String {
        let joined = [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return joined
    }
}

// MARK: - Atomic Installer & Relaunch Helper

public protocol UpdateInstaller: Sendable {
    func canInstallInPlace(targetBundleURL: URL) -> Result<Void, AutoUpdaterError>
    func launchInstallAndRelaunch(
        verifiedUpdate: VerifiedUpdate,
        targetBundleURL: URL,
        currentPID: Int32
    ) throws
}

public struct LiveUpdateInstaller: UpdateInstaller, Sendable {
    public init() {}

    /// Static POSIX `/bin/sh` helper script. All paths and PID are passed strictly as positional
    /// parameters `$1..$4` with zero shell or AppleScript string interpolation.
    public static let installHelperScript: String = #"""
trap '' HUP
PID="$1"
TARGET="$2"
STAGED="$3"
STAGING_ROOT="$4"

cleanup() {
  if [ -n "$STAGING_ROOT" ] && [ -d "$STAGING_ROOT" ]; then
    /bin/rm -rf -- "$STAGING_ROOT" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if [ -z "$PID" ] || [ -z "$TARGET" ] || [ -z "$STAGED" ] || [ -z "$STAGING_ROOT" ]; then
  exit 2
fi
if [ -L "$TARGET" ] || [ ! -d "$TARGET" ] || [ -L "$STAGED" ] || [ ! -d "$STAGED" ]; then
  exit 3
fi

WAITED=0
while [ "$WAITED" -lt 75 ]; do
  if ! /bin/kill -0 "$PID" 2>/dev/null; then
    break
  fi
  /bin/sleep 0.2
  WAITED=$((WAITED + 1))
done

PARENT_DIR="$(/usr/bin/dirname -- "$TARGET")"
APP_NAME="$(/usr/bin/basename -- "$TARGET")"
BACKUP="${PARENT_DIR}/.${APP_NAME}.update-backup.$$"
if [ -e "$BACKUP" ]; then
  BACKUP="${PARENT_DIR}/.${APP_NAME}.update-backup.$$.1"
fi

INSTALLED=0
if /bin/mv -- "$TARGET" "$BACKUP" 2>/dev/null; then
  if /usr/bin/ditto "$STAGED" "$TARGET" 2>/dev/null; then
    /bin/rm -rf -- "$BACKUP" 2>/dev/null || true
    INSTALLED=1
  else
    /bin/rm -rf -- "$TARGET" 2>/dev/null || true
    /bin/mv -- "$BACKUP" "$TARGET" 2>/dev/null || true
    exit 4
  fi
else
  FINDER_SRC="$STAGED"
  STAGED_NAME="$(/usr/bin/basename -- "$STAGED")"
  if [ "$APP_NAME" != "$STAGED_NAME" ]; then
    ALT_STAGED="${STAGING_ROOT}/${APP_NAME}"
    if /bin/mv -- "$STAGED" "$ALT_STAGED" 2>/dev/null; then
      FINDER_SRC="$ALT_STAGED"
    fi
  fi
  if /usr/bin/osascript \
    -e 'on run argv' \
    -e 'set stagedPath to POSIX file (item 1 of argv)' \
    -e 'set destFolder to POSIX file (item 2 of argv)' \
    -e 'tell application "Finder" to duplicate stagedPath to destFolder with replacing' \
    -e 'end run' \
    -- "$FINDER_SRC" "$PARENT_DIR" >/dev/null 2>&1; then
    INSTALLED=1
  else
    exit 5
  fi
fi

if [ "$INSTALLED" -ne 1 ]; then
  exit 6
fi

/usr/bin/xattr -dr com.apple.quarantine -- "$TARGET" 2>/dev/null || true
/usr/bin/open "$TARGET" >/dev/null 2>&1 || true
exit 0
"""#

    /// Builds exact arguments for `/bin/sh` with the static script and positional arguments `$1..$4`.
    public static func buildInstallHelperArguments(
        pid: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        stagingRootURL: URL
    ) -> [String] {
        [
            "-c",
            installHelperScript,
            "--",
            String(pid),
            targetAppURL.path,
            stagedAppURL.path,
            stagingRootURL.path,
        ]
    }

    public func canInstallInPlace(targetBundleURL: URL) -> Result<Void, AutoUpdaterError> {
        guard targetBundleURL.isFileURL else {
            return .failure(.cannotInstallInPlace(
                reason: "Cannot install automatically because the app location is not a local file path."
            ))
        }
        guard targetBundleURL.pathExtension == "app" else {
            return .failure(.cannotInstallInPlace(
                reason: "Automatic updates require running from a packaged .app bundle."
            ))
        }

        let targetPath = targetBundleURL.path
        if targetBundleURL.pathComponents.contains("AppTranslocation") {
            return .failure(.cannotInstallInPlace(
                reason: "Move HermesUsage.app to Applications to enable automatic updates, or open the release page."
            ))
        }

        var targetStat = stat()
        guard Darwin.lstat(targetPath, &targetStat) == 0 else {
            return .failure(.cannotInstallInPlace(
                reason: "Cannot install update because the app bundle could not be found on disk."
            ))
        }
        if (targetStat.st_mode & S_IFMT) == S_IFLNK {
            return .failure(.cannotInstallInPlace(
                reason: "Cannot install update over a symbolic link app bundle."
            ))
        }
        guard (targetStat.st_mode & S_IFMT) == S_IFDIR else {
            return .failure(.cannotInstallInPlace(
                reason: "Target app bundle path is not a directory."
            ))
        }

        let parentURL = targetBundleURL.deletingLastPathComponent()
        let parentPath = parentURL.path
        var parentStat = stat()
        guard stat(parentPath, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR
        else {
            return .failure(.cannotInstallInPlace(
                reason: "Cannot install update because the parent Applications directory is unavailable."
            ))
        }

        // Check whether volume is mounted read-only (e.g. DMG under /Volumes/...)
        var fsInfo = statfs()
        if statfs(parentPath, &fsInfo) == 0 {
            if (fsInfo.f_flags & UInt32(MNT_RDONLY)) != 0 {
                return .failure(.cannotInstallInPlace(
                    reason: "Cannot update an app on a read-only disk image. Move HermesUsage.app to Applications or open the release page."
                ))
            }
        }
        if let volumeValues = try? parentURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           volumeValues.volumeIsReadOnly == true
        {
            return .failure(.cannotInstallInPlace(
                reason: "Cannot update an app on a read-only volume. Move HermesUsage.app to Applications or open the release page."
            ))
        }

        guard Darwin.access(parentPath, W_OK | X_OK) == 0,
              FileManager.default.isWritableFile(atPath: parentPath)
        else {
            return .failure(.cannotInstallInPlace(
                reason: "Cannot write to \(parentPath). Update manually from the GitHub release page."
            ))
        }

        return .success(())
    }

    public func launchInstallAndRelaunch(
        verifiedUpdate: VerifiedUpdate,
        targetBundleURL: URL,
        currentPID: Int32
    ) throws {
        if case .failure(let err) = canInstallInPlace(targetBundleURL: targetBundleURL) {
            throw err
        }

        // Verify staged app and staging root safety before spawning helper with rm -rf cleanup
        var stagedStat = stat()
        guard Darwin.lstat(verifiedUpdate.extractedAppURL.path, &stagedStat) == 0,
              (stagedStat.st_mode & S_IFMT) == S_IFDIR
        else {
            throw AutoUpdaterError.invalidBundle("Verified staged app is missing or invalid.")
        }

        let canonicalStaging = verifiedUpdate.stagingRootURL.resolvingSymlinksInPath().path
        let canonicalStaged = verifiedUpdate.extractedAppURL.resolvingSymlinksInPath().path
        let stagingPrefix = canonicalStaging.hasSuffix("/") ? canonicalStaging : canonicalStaging + "/"
        guard canonicalStaged.hasPrefix(stagingPrefix) else {
            throw AutoUpdaterError.invalidBundle("Staged app is outside staging root.")
        }

        let canonicalTemp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let tempPrefix = canonicalTemp.hasSuffix("/") ? canonicalTemp : canonicalTemp + "/"
        let isInsideSafeTemp = canonicalStaging.hasPrefix(tempPrefix)
            || canonicalStaging.hasPrefix("/private/tmp/")
            || canonicalStaging.hasPrefix("/tmp/")
            || canonicalStaging.hasPrefix("/private/var/folders/")
            || canonicalStaging.hasPrefix("/var/folders/")
        guard isInsideSafeTemp,
              canonicalStaging != canonicalTemp,
              canonicalStaging != "/",
              canonicalStaging != "/tmp",
              canonicalStaging != "/private/tmp"
        else {
            throw AutoUpdaterError.installLaunchFailed("Refusing to launch installer with unsafe staging root.")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = Self.buildInstallHelperArguments(
            pid: currentPID,
            targetAppURL: targetBundleURL,
            stagedAppURL: verifiedUpdate.extractedAppURL,
            stagingRootURL: verifiedUpdate.stagingRootURL
        )
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw AutoUpdaterError.installLaunchFailed(error.localizedDescription)
        }
    }
}

// MARK: - Update State & Coordinator

public enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(checkedAt: Date, latestVersion: SemVer?)
    case available(UpdateRelease)
    case downloading(UpdateRelease)
    case verifying(UpdateRelease)
    case installing(UpdateRelease)
    case failed(message: String, release: UpdateRelease?)
}

private struct SendableTimerBox: @unchecked Sendable {
    let timer: Timer
}

/// Thread-safe handle container so `deinit` can invalidate scheduler resources cleanly on macOS 13+.
private final class SchedulerResourceHandles: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var activeTask: Task<Void, Never>?

    func set(timer: Timer, wakeObserver: NSObjectProtocol) {
        lock.lock()
        let oldTimer = self.timer
        let oldObserver = self.wakeObserver
        self.timer = timer
        self.wakeObserver = wakeObserver
        lock.unlock()

        oldTimer?.invalidate()
        if let oldObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(oldObserver)
        }
    }

    func setActiveTask(_ task: Task<Void, Never>?) {
        lock.lock()
        self.activeTask = task
        lock.unlock()
    }

    var isRunning: Bool {
        lock.lock()
        let active = timer != nil || wakeObserver != nil
        lock.unlock()
        return active
    }

    func tearDown() {
        lock.lock()
        let t = timer
        let obs = wakeObserver
        let task = activeTask
        timer = nil
        wakeObserver = nil
        activeTask = nil
        lock.unlock()

        task?.cancel()
        if let obs {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let t {
            if Thread.isMainThread {
                t.invalidate()
            } else {
                let box = SendableTimerBox(timer: t)
                DispatchQueue.main.async {
                    box.timer.invalidate()
                }
            }
        }
    }
}

@MainActor
public final class AutoUpdater: ObservableObject {
    @Published public private(set) var state: UpdateState = .idle
    @Published public private(set) var lastCheckedAt: Date?
    @Published public private(set) var dismissedForSessionVersion: SemVer?
    @Published public private(set) var skippedVersion: SemVer?
    @Published private var isFailureDismissed: Bool = false

    public let currentVersion: SemVer?
    public let currentVersionDisplay: String
    public let isReleaseChannel: Bool

    private let bundleURL: URL
    private let userDefaults: UserDefaults
    private let nowProvider: () -> Date
    private let transport: UpdateTransport
    private let verifier: UpdateVerifier
    private let installer: UpdateInstaller
    private let onTerminate: @MainActor () -> Void
    private let openURLHandler: @MainActor (URL) -> Void

    private let schedulerHandles = SchedulerResourceHandles()

    public init(
        currentVersionString: String,
        isReleaseChannel: Bool,
        bundleURL: URL = Bundle.main.bundleURL,
        userDefaults: UserDefaults = .standard,
        nowProvider: @escaping () -> Date = Date.init,
        transport: UpdateTransport = URLSessionUpdateTransport(),
        verifier: UpdateVerifier = LiveUpdateVerifier(),
        installer: UpdateInstaller = LiveUpdateInstaller(),
        onTerminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) },
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        let trimmed = currentVersionString.trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentVersion = SemVer(parsing: trimmed)
        self.currentVersionDisplay = trimmed.isEmpty ? "0.0.0" : trimmed
        self.isReleaseChannel = isReleaseChannel
        self.bundleURL = bundleURL
        self.userDefaults = userDefaults
        self.nowProvider = nowProvider
        self.transport = transport
        self.verifier = verifier
        self.installer = installer
        self.onTerminate = onTerminate
        self.openURLHandler = openURL

        if let storedTimestamp = userDefaults.object(forKey: AutoUpdaterDefaults.lastUpdateCheckAtKey) as? Double,
           storedTimestamp > 0
        {
            self.lastCheckedAt = Date(timeIntervalSince1970: storedTimestamp)
        }
        if let storedSkipped = userDefaults.string(forKey: AutoUpdaterDefaults.skippedVersionKey) {
            self.skippedVersion = SemVer(parsing: storedSkipped)
        }
    }

    deinit {
        schedulerHandles.tearDown()
    }

    /// True when the update banner should be displayed in the UI.
    public var isUpdateBannerVisible: Bool {
        switch state {
        case .idle, .checking, .upToDate:
            return false
        case .available(let release):
            if dismissedForSessionVersion == release.version {
                return false
            }
            if skippedVersion == release.version {
                return false
            }
            return true
        case .downloading, .verifying, .installing:
            return true
        case .failed(_, let release):
            if isFailureDismissed {
                return false
            }
            if let release, dismissedForSessionVersion == release.version {
                return false
            }
            return true
        }
    }

    /// The release associated with the current update state, if any.
    public var availableRelease: UpdateRelease? {
        switch state {
        case .available(let release),
             .downloading(let release),
             .verifying(let release),
             .installing(let release):
            return release
        case .failed(_, let release):
            return release
        case .idle, .checking, .upToDate:
            return nil
        }
    }

    /// True while a check, download, verification, or install operation is in progress.
    public var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return true
        case .idle, .upToDate, .available, .failed:
            return false
        }
    }

    /// True if automatic once-a-day update checks are active for this build.
    /// Untagged/dev (`0.0.0`) and unparseable version builds do not auto-nag.
    public var isAutomaticCheckEnabled: Bool {
        guard let currentVersion else { return false }
        return currentVersion != SemVer(0, 0, 0)
    }

    /// Starts the hourly `.common` RunLoop scheduler and system wake observer, and runs an
    /// immediate `checkIfDue()`. Safe to call multiple times (idempotent).
    public func start() {
        guard !schedulerHandles.isRunning else { return }

        let timer = Timer(
            timeInterval: AutoUpdaterDefaults.schedulerTickIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkIfDue()
            }
        }
        RunLoop.main.add(timer, forMode: .common)

        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkIfDue()
            }
        }

        schedulerHandles.set(timer: timer, wakeObserver: observer)
        checkIfDue()
    }

    /// Stops the scheduler, wake observer, and cancels any in-flight update task.
    public func stop() {
        schedulerHandles.tearDown()
    }

    /// Performs an automatic check at most once every 24 hours (`86_400` seconds).
    /// Skips automatic checks on untagged/dev (`0.0.0`) or invalid version builds.
    /// Never interrupts an active `.checking`/`.downloading`/`.verifying`/`.installing` operation.
    @discardableResult
    public func checkIfDue() -> Task<Void, Never>? {
        guard !isBusy else { return nil }
        guard isAutomaticCheckEnabled else { return nil }

        let now = nowProvider()
        if let lastCheckedAt {
            let elapsed = now.timeIntervalSince(lastCheckedAt)
            if elapsed >= 0 && elapsed < AutoUpdaterDefaults.checkIntervalSeconds {
                return nil
            }
        }

        return checkNow(userInitiated: false)
    }

    /// Checks GitHub for the latest release immediately, bypassing the 24-hour throttle.
    /// Never interrupts an active `.checking`/`.downloading`/`.verifying`/`.installing` operation.
    @discardableResult
    public func checkNow(userInitiated: Bool = true) -> Task<Void, Never>? {
        guard !isBusy else { return nil }

        let previousState = state
        if userInitiated {
            dismissedForSessionVersion = nil
            isFailureDismissed = false
        }
        state = .checking

        let userAgentVersion = currentVersion?.displayString ?? currentVersionDisplay
        let transport = self.transport

        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.schedulerHandles.setActiveTask(nil) }

            do {
                let latest = try await transport.fetchLatestRelease(userAgentVersion: userAgentVersion)
                if Task.isCancelled {
                    self.state = previousState
                    return
                }

                let checkedAt = self.nowProvider()
                self.recordLastCheckedAt(checkedAt)

                guard let release = latest else {
                    self.state = .upToDate(checkedAt: checkedAt, latestVersion: nil)
                    return
                }

                let isNewer: Bool
                if let current = self.currentVersion {
                    isNewer = release.version > current
                } else {
                    // Unparseable local version: on manual check, still offer the latest release.
                    isNewer = true
                }

                if isNewer {
                    if userInitiated && self.skippedVersion == release.version {
                        self.clearSkippedVersion()
                    }
                    self.isFailureDismissed = false
                    self.state = .available(release)
                } else {
                    self.state = .upToDate(checkedAt: checkedAt, latestVersion: release.version)
                }
            } catch is CancellationError {
                self.state = previousState
            } catch {
                if userInitiated {
                    self.isFailureDismissed = false
                    self.state = .failed(message: error.localizedDescription, release: nil)
                } else {
                    // Background check errors (e.g., offline right after wake) should not spam
                    // the user or consume the 24h window.
                    self.state = previousState
                }
            }
        }

        schedulerHandles.setActiveTask(task)
        return task
    }

    /// Downloads, verifies, and atomically installs the currently available release, then terminates.
    @discardableResult
    public func installAvailableUpdate() -> Task<Void, Never>? {
        guard !isBusy else { return nil }
        guard let release = availableRelease else { return nil }

        isFailureDismissed = false

        // Pre-flight installability check before spending bandwidth downloading the archive.
        if case .failure(let preflightError) = installer.canInstallInPlace(targetBundleURL: bundleURL) {
            state = .failed(message: preflightError.localizedDescription, release: release)
            return nil
        }

        state = .downloading(release)

        let userAgentVersion = currentVersion?.displayString ?? currentVersionDisplay
        let transport = self.transport
        let verifier = self.verifier
        let installer = self.installer
        let bundleURL = self.bundleURL
        let currentPID = ProcessInfo.processInfo.processIdentifier

        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.schedulerHandles.setActiveTask(nil) }

            var downloadDir: URL?
            var verifiedStagingRoot: URL?

            do {
                let privateDownloadDir = try UpdateSecurity.createPrivateTempDirectory(
                    prefix: "hermes-usage-download"
                )
                downloadDir = privateDownloadDir

                let zipURL = try await transport.downloadAsset(
                    from: release.downloadURL,
                    expectedSHA256: release.expectedSHA256,
                    userAgentVersion: userAgentVersion,
                    destinationDirectory: privateDownloadDir
                )

                try Task.checkCancellation()
                self.state = .verifying(release)

                let verified = try await verifier.verify(
                    zipURL: zipURL,
                    expectedRelease: release,
                    runningAppURL: bundleURL
                )
                verifiedStagingRoot = verified.stagingRootURL

                // Zip archive is no longer needed once extraction & verification succeeded.
                try? FileManager.default.removeItem(at: privateDownloadDir)
                downloadDir = nil

                try Task.checkCancellation()
                self.state = .installing(release)

                try installer.launchInstallAndRelaunch(
                    verifiedUpdate: verified,
                    targetBundleURL: bundleURL,
                    currentPID: currentPID
                )
                // Ownership of stagingRoot now belongs to the detached install helper.
                verifiedStagingRoot = nil

                self.onTerminate()
            } catch is CancellationError {
                if let downloadDir {
                    try? FileManager.default.removeItem(at: downloadDir)
                }
                if let verifiedStagingRoot {
                    try? FileManager.default.removeItem(at: verifiedStagingRoot)
                }
                self.state = .available(release)
            } catch {
                if let downloadDir {
                    try? FileManager.default.removeItem(at: downloadDir)
                }
                if let verifiedStagingRoot {
                    try? FileManager.default.removeItem(at: verifiedStagingRoot)
                }
                self.isFailureDismissed = false
                self.state = .failed(message: error.localizedDescription, release: release)
            }
        }

        schedulerHandles.setActiveTask(task)
        return task
    }

    /// Dismisses the current update or error banner for the rest of this app session.
    public func dismissForSession() {
        switch state {
        case .available(let release):
            dismissedForSessionVersion = release.version
        case .failed(_, let release):
            isFailureDismissed = true
            if let release {
                dismissedForSessionVersion = release.version
            }
        case .idle, .checking, .upToDate, .downloading, .verifying, .installing:
            break
        }
    }

    /// Persistently skips notifications for `version` until a newer version ships or the user
    /// runs a manual `checkNow(userInitiated: true)`.
    public func skipVersion(_ version: SemVer) {
        skippedVersion = version
        userDefaults.set(version.displayString, forKey: AutoUpdaterDefaults.skippedVersionKey)
    }

    /// Opens the validated GitHub release page in the user's default browser.
    @discardableResult
    public func openReleasePage(_ release: UpdateRelease? = nil) -> Bool {
        let candidate = release?.releasePageURL
            ?? availableRelease?.releasePageURL
            ?? AutoUpdaterDefaults.releasesPageURL
        guard let validated = try? UpdateSecurity.validateReleasePageURL(candidate) else {
            return false
        }
        openURLHandler(validated)
        return true
    }

    private func recordLastCheckedAt(_ date: Date) {
        lastCheckedAt = date
        userDefaults.set(date.timeIntervalSince1970, forKey: AutoUpdaterDefaults.lastUpdateCheckAtKey)
    }

    private func clearSkippedVersion() {
        skippedVersion = nil
        userDefaults.removeObject(forKey: AutoUpdaterDefaults.skippedVersionKey)
    }
}
