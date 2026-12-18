// Standalone XCTest-free unit test suite for AutoUpdater.swift.
// Compiled and run independently of HermesUsage.swift:
//   xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
//     -framework SwiftUI -framework AppKit \
//     AutoUpdater.swift Tests/AutoUpdaterTests.swift -o /tmp/autoupdater-tests
import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation

// MARK: - Test Harness

@MainActor
private var failures = 0
@MainActor
private var passes = 0

@MainActor
private func expect(_ cond: Bool, _ label: String) {
    if cond {
        passes += 1
        print("  ✓ \(label)")
    } else {
        failures += 1
        print("  ✗ FAIL: \(label)")
    }
}

private final class TempWorkspace {
    let root: URL

    init(prefix: String = "hermes-autoupdater-tests") throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanup() {
        // Restore writable permissions on any read-only subdirectories before removal.
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                _ = Darwin.chmod(url.path, 0o700)
            }
        }
        _ = Darwin.chmod(root.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }
}

private func makeSampleRelease(
    version: SemVer = SemVer(1, 4, 0),
    sha256: String? = String(repeating: "a", count: 64)
) -> UpdateRelease {
    UpdateRelease(
        version: version,
        tagName: version.tagString,
        title: "Hermes Usage \(version.tagString)",
        releaseNotes: "Bug fixes and improvements",
        releasePageURL: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/\(version.tagString)")!,
        downloadURL: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/\(version.tagString)/HermesUsage-notarized-stapled.zip")!,
        assetName: AutoUpdaterDefaults.expectedAssetName,
        assetSize: 4_096,
        expectedSHA256: sha256,
        publishedAt: Date(timeIntervalSince1970: 1_750_000_000)
    )
}

private func makeEphemeralUserDefaults() -> (UserDefaults, String) {
    let suite = "ca.andrehugo.hermes-usage.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
}

/// Deterministic async gate to eliminate fixed sleep() calls in concurrency tests.
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if opened {
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        opened = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for cont in pending {
            cont.resume()
        }
    }
}

/// Deterministic condition poller with a generous ceiling so tests finish in milliseconds
/// without fixed sleeps or Swift-6-incompatible `RunLoop.run` calls inside async contexts.
@MainActor
private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !predicate() {
        if Date() >= deadline { return false }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return true
}

private final class MockURLProtocolStore: @unchecked Sendable {
    static let shared = MockURLProtocolStore()
    private let lock = NSLock()
    private var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    func set(_ block: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        handler = block
        lock.unlock()
    }

    func current() -> (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? {
        lock.lock()
        let h = handler
        lock.unlock()
        return h
    }
}

/// Mock URLProtocol for testing URLSessionUpdateTransport HTTP status, headers, redirects, and streaming.
private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    static func setHandler(_ block: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        MockURLProtocolStore.shared.set(block)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let currentHandler = MockURLProtocolStore.shared.current() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Mocks

private final class MockTransport: UpdateTransport, @unchecked Sendable {
    private let lock = NSLock()
    var fetchHandler: @Sendable (String) async throws -> UpdateRelease?
    var downloadHandler: @Sendable (URL, String?, String, URL) async throws -> URL
    private(set) var fetchCount = 0
    private(set) var downloadCount = 0
    private(set) var lastDownloadDir: URL?

    init(
        fetchHandler: @escaping @Sendable (String) async throws -> UpdateRelease? = { _ in nil },
        downloadHandler: @escaping @Sendable (URL, String?, String, URL) async throws -> URL = { _, _, _, dir in
            let zip = dir.appendingPathComponent(AutoUpdaterDefaults.expectedAssetName)
            try Data("fake-zip".utf8).write(to: zip)
            return zip
        }
    ) {
        self.fetchHandler = fetchHandler
        self.downloadHandler = downloadHandler
    }

    func fetchLatestRelease(userAgentVersion: String) async throws -> UpdateRelease? {
        let handler = lock.withLock {
            fetchCount += 1
            return fetchHandler
        }
        return try await handler(userAgentVersion)
    }

    func downloadAsset(
        from url: URL,
        expectedSHA256: String?,
        userAgentVersion: String,
        destinationDirectory: URL
    ) async throws -> URL {
        let handler = lock.withLock {
            downloadCount += 1
            lastDownloadDir = destinationDirectory
            return downloadHandler
        }
        return try await handler(url, expectedSHA256, userAgentVersion, destinationDirectory)
    }
}

private final class MockVerifier: UpdateVerifier, @unchecked Sendable {
    private let lock = NSLock()
    var verifyHandler: @Sendable (URL, UpdateRelease, URL) async throws -> VerifiedUpdate
    private(set) var verifyCount = 0

    init(
        verifyHandler: @escaping @Sendable (URL, UpdateRelease, URL) async throws -> VerifiedUpdate = { _, release, _ in
            let stageRoot = try UpdateSecurity.createPrivateTempDirectory(prefix: "mock-stage")
            let appURL = stageRoot.appendingPathComponent("HermesUsage.app", isDirectory: true)
            try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
            return VerifiedUpdate(
                stagingRootURL: stageRoot,
                extractedAppURL: appURL,
                version: release.version,
                bundleIdentifier: AutoUpdaterDefaults.expectedBundleIdentifier,
                teamIdentifier: "TEAM123456"
            )
        }
    ) {
        self.verifyHandler = verifyHandler
    }

    func verify(zipURL: URL, expectedRelease: UpdateRelease, runningAppURL: URL) async throws -> VerifiedUpdate {
        let handler = lock.withLock {
            verifyCount += 1
            return verifyHandler
        }
        return try await handler(zipURL, expectedRelease, runningAppURL)
    }
}

private final class MockInstaller: UpdateInstaller, @unchecked Sendable {
    private let lock = NSLock()
    var canInstallResult: Result<Void, AutoUpdaterError> = .success(())
    var launchHandler: @Sendable (VerifiedUpdate, URL, Int32) throws -> Void = { _, _, _ in }
    private(set) var launchCount = 0
    private(set) var lastVerifiedUpdate: VerifiedUpdate?

    func canInstallInPlace(targetBundleURL: URL) -> Result<Void, AutoUpdaterError> {
        lock.lock()
        let result = canInstallResult
        lock.unlock()
        return result
    }

    func launchInstallAndRelaunch(
        verifiedUpdate: VerifiedUpdate,
        targetBundleURL: URL,
        currentPID: Int32
    ) throws {
        lock.lock()
        launchCount += 1
        lastVerifiedUpdate = verifiedUpdate
        let handler = launchHandler
        lock.unlock()
        try handler(verifiedUpdate, targetBundleURL, currentPID)
    }
}

// MARK: - Zip Creation Helper for Real Verifier Tests

private func createZipWithDitto(sourceDirectory: URL, destinationZip: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = ["-c", "-k", "--keepParent", "--norsrc", sourceDirectory.path, destinationZip.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "AutoUpdaterTests", code: Int(process.terminationStatus))
    }
}

private func createZipOfDirectoryContents(directory: URL, destinationZip: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = ["-c", "-k", "--norsrc", directory.path, destinationZip.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "AutoUpdaterTests", code: Int(process.terminationStatus))
    }
}

private func createSyntheticApp(
    in parentDir: URL,
    appName: String = "HermesUsage.app",
    bundleID: String? = "ca.andrehugo.hermes-usage",
    shortVersion: String? = "1.4.0"
) throws -> URL {
    let appURL = parentDir.appendingPathComponent(appName, isDirectory: true)
    let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

    var plist: [String: Any] = ["CFBundleName": "Hermes Usage"]
    if let bundleID { plist["CFBundleIdentifier"] = bundleID }
    if let shortVersion { plist["CFBundleShortVersionString"] = shortVersion }

    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
    return appURL
}

// MARK: - Test Suites

@MainActor
private func testSemVer() {
    print("1. SemVer parsing, formatting, and comparison")

    let v1 = SemVer(parsing: "1.3.1")
    expect(v1 == SemVer(1, 3, 1), "parses '1.3.1'")
    expect(v1?.displayString == "1.3.1", "displayString is '1.3.1'")
    expect(v1?.tagString == "v1.3.1", "tagString is 'v1.3.1'")
    expect(v1?.description == "1.3.1", "description matches displayString")

    expect(SemVer(parsing: "v1.3.1") == SemVer(1, 3, 1), "parses leading lowercase 'v'")
    expect(SemVer(parsing: "V1.3.1") == SemVer(1, 3, 1), "parses leading uppercase 'V'")
    expect(SemVer(parsing: "0.0.0") == SemVer(0, 0, 0), "parses '0.0.0'")
    expect(SemVer(parsing: "v10.20.300") == SemVer(10, 20, 300), "parses multi-digit components")

    let invalidInputs = [
        "",
        "v",
        "V",
        "vv1.2.3",
        "1.2",
        "1.2.3.4",
        "1.2.3-rc.1",
        "v1.2.3-beta.2",
        "1.2.3+build.42",
        "-1.2.3",
        "1.-2.3",
        "1.2.-3",
        "+1.2.3",
        "01.2.3",
        "1.02.3",
        "1.2.03",
        " 1.2.3",
        "1.2.3 ",
        "1.2.3\n",
        "1.2.a",
        "a.b.c",
        "1..3",
        ".1.2.3",
        "١.٢.٣",
    ]
    for bad in invalidInputs {
        expect(SemVer(parsing: bad) == nil, "rejects invalid version '\(bad.debugDescription)'")
    }

    expect(SemVer(0, 0, 0) < SemVer(0, 0, 1), "0.0.0 < 0.0.1")
    expect(SemVer(0, 0, 9) < SemVer(0, 1, 0), "0.0.9 < 0.1.0")
    expect(SemVer(1, 3, 9) < SemVer(1, 3, 10), "1.3.9 < 1.3.10")
    expect(SemVer(1, 9, 9) < SemVer(1, 10, 0), "1.9.9 < 1.10.0")
    expect(SemVer(1, 99, 99) < SemVer(2, 0, 0), "1.99.99 < 2.0.0")
    expect(!(SemVer(1, 3, 1) < SemVer(1, 3, 1)), "equal versions not less-than")
    expect(Set([SemVer(1, 3, 1), SemVer(parsing: "v1.3.1")!]).count == 1, "SemVer Hashable equality")
}

@MainActor
private func testGitHubParsingAndSecurity(workspace: TempWorkspace) async {
    print("2. GitHub JSON decoding, URL allowlist, and SHA-256 verification")

    let validDigestHex = String(repeating: "aB", count: 32)
    let validJSON = """
    {
      "tag_name": "v1.4.2",
      "name": "Hermes Usage 1.4.2",
      "body": "Fixes and improvements.",
      "html_url": "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.4.2",
      "draft": false,
      "prerelease": false,
      "published_at": "2026-12-01T10:20:30Z",
      "assets": [
        {
          "name": "checksums.txt",
          "browser_download_url": "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.2/checksums.txt",
          "size": 128
        },
        {
          "name": "HermesUsage-notarized-stapled.zip",
          "browser_download_url": "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.2/HermesUsage-notarized-stapled.zip",
          "size": 1048576,
          "digest": "sha256:\(validDigestHex)"
        }
      ]
    }
    """

    do {
        let parsed = try UpdateRelease.parse(fromJSON: Data(validJSON.utf8))
        expect(parsed != nil, "valid GitHub release JSON parses")
        expect(parsed?.version == SemVer(1, 4, 2), "parsed version is 1.4.2")
        expect(parsed?.assetName == "HermesUsage-notarized-stapled.zip", "exact asset matched")
        expect(parsed?.expectedSHA256 == validDigestHex.lowercased(), "SHA-256 digest normalized to lowercase")
        expect(parsed?.publishedAt != nil, "ISO8601 published_at parsed")
        expect(parsed?.title == "Hermes Usage 1.4.2", "title parsed")
    } catch {
        expect(false, "valid JSON should not throw: \(error)")
    }

    // Absent digest is optional -> nil
    let noDigestPayload = GitHubReleasePayload(
        tagName: "v1.4.2",
        name: nil,
        body: nil,
        htmlURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.4.2",
        draft: false,
        prerelease: false,
        assets: [
            GitHubReleaseAssetPayload(
                name: "HermesUsage-notarized-stapled.zip",
                browserDownloadURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.2/HermesUsage-notarized-stapled.zip",
                size: 512,
                digest: nil
            ),
        ]
    )
    do {
        let parsed = try UpdateRelease.parse(from: noDigestPayload)
        expect(parsed?.expectedSHA256 == nil, "missing digest yields nil expectedSHA256")
        expect(parsed?.title == "v1.4.2", "nil title falls back to tagString")
    } catch {
        expect(false, "no-digest release should parse: \(error)")
    }

    // Draft & prerelease skipped
    do {
        let draft = GitHubReleasePayload(
            tagName: "v1.5.0",
            htmlURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.5.0",
            draft: true,
            prerelease: false,
            assets: []
        )
        expect(try UpdateRelease.parse(from: draft) == nil, "draft release is ignored (nil)")

        let prerelease = GitHubReleasePayload(
            tagName: "v1.5.0",
            htmlURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.5.0",
            draft: false,
            prerelease: true,
            assets: []
        )
        expect(try UpdateRelease.parse(from: prerelease) == nil, "prerelease is ignored (nil)")
    } catch {
        expect(false, "draft/prerelease skipping should not throw: \(error)")
    }

    // Prerelease tag string rejected even if prerelease=false
    do {
        let badTag = GitHubReleasePayload(
            tagName: "v1.5.0-rc.1",
            htmlURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.5.0-rc.1",
            draft: false,
            prerelease: false,
            assets: []
        )
        _ = try UpdateRelease.parse(from: badTag)
        expect(false, "invalid prerelease tag should throw")
    } catch let err as AutoUpdaterError {
        expect(err == .invalidReleaseVersion("v1.5.0-rc.1"), "rejects -rc.1 tag with invalidReleaseVersion")
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    // Missing expected asset rejected
    do {
        let wrongAsset = GitHubReleasePayload(
            tagName: "v1.5.0",
            htmlURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.5.0",
            assets: [
                GitHubReleaseAssetPayload(
                    name: "HermesUsage-notarized-stapled.zip.sha256",
                    browserDownloadURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.5.0/HermesUsage-notarized-stapled.zip.sha256"
                ),
            ]
        )
        _ = try UpdateRelease.parse(from: wrongAsset)
        expect(false, "missing exact asset should throw")
    } catch let err as AutoUpdaterError {
        expect(err == .missingReleaseAsset("HermesUsage-notarized-stapled.zip"), "requires exact asset name match")
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    // Oversized asset rejected upfront
    do {
        let huge = GitHubReleasePayload(
            tagName: "v1.5.0",
            htmlURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.5.0",
            assets: [
                GitHubReleaseAssetPayload(
                    name: "HermesUsage-notarized-stapled.zip",
                    browserDownloadURL: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.5.0/HermesUsage-notarized-stapled.zip",
                    size: AutoUpdaterDefaults.maxDownloadBytes + 1
                ),
            ]
        )
        _ = try UpdateRelease.parse(from: huge)
        expect(false, "oversized asset should throw")
    } catch let err as AutoUpdaterError {
        expect(err == .downloadTooLarge(maxBytes: AutoUpdaterDefaults.maxDownloadBytes), "rejects asset > 50 MiB")
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    // Bad digests rejected
    for badDigest in ["md5:" + String(repeating: "a", count: 32), "sha256:abcd", "sha256:" + String(repeating: "z", count: 64), ""] {
        do {
            _ = try UpdateSecurity.parseSHA256Digest(badDigest)
            expect(false, "malformed digest '\(badDigest)' should throw")
        } catch let err as AutoUpdaterError {
            expect(err == .invalidDigest(badDigest), "rejects malformed digest '\(badDigest)'")
        } catch {
            expect(false, "unexpected error for digest: \(error)")
        }
    }

    // Trusted download URLs accepted
    let validDownloadURLs = [
        "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip",
        "https://objects.githubusercontent.com/github-production-release-asset-123/456?X-Amz-Signature=deadbeef",
        "https://release-assets.githubusercontent.com/github-production-release-asset-123/456",
        "https://api.github.com/repos/cortexuvula/hermes-usage-menubar/releases/assets/999",
    ]
    for raw in validDownloadURLs {
        do {
            _ = try UpdateSecurity.validateDownloadURLString(raw, requireRepoScopedPath: true)
            expect(true, "accepts trusted download URL \(raw)")
        } catch {
            expect(false, "should accept trusted download URL \(raw): \(error)")
        }
    }

    // Untrusted download URLs rejected
    let rejectedDownloadURLs = [
        "http://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip",
        "file:///etc/passwd",
        "https://evil.example.com/HermesUsage-notarized-stapled.zip",
        "https://github.com.evil.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip",
        "https://user:pass@github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip",
        "https://github.com:8443/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip",
        "https://github.com/evil/repo/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip",
        "https://api.github.com/repos/evil/repo/releases/assets/123",
        "https://github.com/cortexuvula/hermes-usage-menubar/../../evil/repo/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip",
        "https://github.com/cortexuvula/hermes-usage-menubar/%2e%2e/%2e%2e/evil/repo/x.zip",
        "https://objects.githubusercontent.com/a/..%2fb/file.zip",
        "https://objects.githubusercontent.com/a\\b/file.zip",
    ]
    for raw in rejectedDownloadURLs {
        do {
            _ = try UpdateSecurity.validateDownloadURLString(raw, requireRepoScopedPath: true)
            expect(false, "should reject untrusted download URL \(raw)")
        } catch let err as AutoUpdaterError {
            if case .untrustedURL = err {
                expect(true, "rejects untrusted download URL \(raw)")
            } else {
                expect(false, "expected untrustedURL for \(raw), got \(err)")
            }
        } catch {
            expect(false, "unexpected error for \(raw): \(error)")
        }
    }

    // Untrusted release page URLs rejected
    let rejectedPageURLs = [
        "http://github.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.4.0",
        "https://objects.githubusercontent.com/cortexuvula/hermes-usage-menubar/releases/tag/v1.4.0",
        "https://github.com/otheruser/hermes-usage-menubar/releases/tag/v1.4.0",
        "https://github.com/cortexuvula/hermes-usage-menubar/../../otheruser/repo",
    ]
    for raw in rejectedPageURLs {
        do {
            _ = try UpdateSecurity.validateReleasePageURLString(raw)
            expect(false, "should reject untrusted release page URL \(raw)")
        } catch let err as AutoUpdaterError {
            if case .untrustedURL = err {
                expect(true, "rejects untrusted release page URL \(raw)")
            } else {
                expect(false, "expected untrustedURL for \(raw), got \(err)")
            }
        } catch {
            expect(false, "unexpected error for \(raw): \(error)")
        }
    }

    // URLSessionUpdateTransport rejects untrusted URL, cross-repo GitHub URL, and pre-cancelled Task offline
    let liveTransport = URLSessionUpdateTransport()
    do {
        _ = try await liveTransport.downloadAsset(
            from: URL(string: "https://evil.example.com/a.zip")!,
            expectedSHA256: nil,
            userAgentVersion: "1.3.1",
            destinationDirectory: workspace.root
        )
        expect(false, "URLSessionUpdateTransport should reject untrusted URL")
    } catch let err as AutoUpdaterError {
        if case .untrustedURL = err {
            expect(true, "URLSessionUpdateTransport blocks untrusted URL offline")
        } else {
            expect(false, "expected untrustedURL, got \(err)")
        }
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    do {
        _ = try await liveTransport.downloadAsset(
            from: URL(string: "https://github.com/evil/other-repo/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip")!,
            expectedSHA256: nil,
            userAgentVersion: "1.3.1",
            destinationDirectory: workspace.root
        )
        expect(false, "URLSessionUpdateTransport should reject cross-repo github.com download URL")
    } catch let err as AutoUpdaterError {
        if case .untrustedURL = err {
            expect(true, "URLSessionUpdateTransport blocks cross-repo github.com download URL")
        } else {
            expect(false, "expected untrustedURL, got \(err)")
        }
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    let crossRepoTransport = URLSessionUpdateTransport(
        endpointURL: URL(string: "https://api.github.com/repos/evil/other-repo/releases/latest")!
    )
    do {
        _ = try await crossRepoTransport.fetchLatestRelease(userAgentVersion: "1.3.1")
        expect(false, "URLSessionUpdateTransport should reject cross-repo api.github.com endpoint")
    } catch let err as AutoUpdaterError {
        if case .untrustedURL = err {
            expect(true, "URLSessionUpdateTransport blocks cross-repo api.github.com endpoint")
        } else {
            expect(false, "expected untrustedURL, got \(err)")
        }
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    // Pre-cancelled Task throws CancellationError immediately in both metadata & download delegates
    let preCancelledMeta = Task<Bool, Never> {
        withUnsafeCurrentTask { $0?.cancel() }
        do {
            _ = try await liveTransport.fetchLatestRelease(userAgentVersion: "1.3.1")
            return false
        } catch is CancellationError {
            return true
        } catch {
            return false
        }
    }
    expect(await preCancelledMeta.value, "pre-cancelled fetchLatestRelease resumes with CancellationError")

    let preCancelledDownload = Task<Bool, Never> {
        withUnsafeCurrentTask { $0?.cancel() }
        do {
            _ = try await liveTransport.downloadAsset(
                from: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip")!,
                expectedSHA256: nil,
                userAgentVersion: "1.3.1",
                destinationDirectory: workspace.root
            )
            return false
        } catch is CancellationError {
            return true
        } catch {
            return false
        }
    }
    expect(await preCancelledDownload.value, "pre-cancelled downloadAsset resumes with CancellationError")

    // File SHA-256 verification (match + mismatch)
    let sampleFile = workspace.root.appendingPathComponent("payload.bin")
    let sampleBytes = Data("hermes-usage-test-payload-bytes".utf8)
    do {
        try sampleBytes.write(to: sampleFile)
        let expected = SHA256.hash(data: sampleBytes).map { String(format: "%02x", $0) }.joined()
        let computed = try UpdateSecurity.sha256Hex(ofFileAt: sampleFile)
        expect(computed == expected, "streaming sha256Hex matches CryptoKit.SHA256")
        try UpdateSecurity.verifySHA256(fileAt: sampleFile, expectedHex: expected.uppercased())
        expect(true, "verifySHA256 succeeds on matching digest (case-insensitive)")

        let wrongHex = String(repeating: "0", count: 64)
        do {
            try UpdateSecurity.verifySHA256(fileAt: sampleFile, expectedHex: wrongHex)
            expect(false, "verifySHA256 should throw on mismatch")
        } catch let err as AutoUpdaterError {
            expect(err == .digestMismatch(expected: wrongHex, actual: expected), "verifySHA256 throws digestMismatch")
        }
    } catch {
        expect(false, "SHA-256 file test failed: \(error)")
    }
}

@MainActor
private func testDailyThrottleAndScheduling() async {
    print("3. 24-hour throttle, persistence, dev build suppression, and busy guard")

    let (defaults, suite) = makeEphemeralUserDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    var now = Date(timeIntervalSince1970: 1_760_000_000)
    let release14 = makeSampleRelease(version: SemVer(1, 4, 0))
    let transport = MockTransport(fetchHandler: { _ in release14 })

    let updater = AutoUpdater(
        currentVersionString: "1.3.1",
        isReleaseChannel: true,
        userDefaults: defaults,
        nowProvider: { now },
        transport: transport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {}
    )

    expect(updater.currentVersion == SemVer(1, 3, 1), "parses currentVersion 1.3.1")
    expect(updater.isAutomaticCheckEnabled, "automatic checks enabled for 1.3.1")

    // First check fires
    let firstTask = updater.checkIfDue()
    expect(firstTask != nil, "first checkIfDue() schedules a check")
    await firstTask?.value
    expect(transport.fetchCount == 1, "transport fetched once on first check")
    expect(updater.state == .available(release14), "state transitioned to .available(1.4.0)")
    expect(updater.lastCheckedAt == now, "lastCheckedAt recorded")
    expect(
        defaults.double(forKey: AutoUpdaterDefaults.lastUpdateCheckAtKey) == now.timeIntervalSince1970,
        "lastCheckedAt persisted under ca.andrehugo.hermes-usage.lastUpdateCheckAt"
    )

    // 23h 59m 59s later -> skipped
    now = now.addingTimeInterval(86_399)
    let skippedTask = updater.checkIfDue()
    expect(skippedTask == nil, "checkIfDue() skips at 23h59m59s")
    expect(transport.fetchCount == 1, "no extra fetch inside 24h window")

    // New instance sharing UserDefaults respects persisted timestamp
    let reloaded = AutoUpdater(
        currentVersionString: "1.3.1",
        isReleaseChannel: true,
        userDefaults: defaults,
        nowProvider: { now },
        transport: transport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {}
    )
    expect(reloaded.lastCheckedAt != nil, "new AutoUpdater instance loads persisted lastCheckedAt")
    expect(reloaded.checkIfDue() == nil, "reloaded instance still throttled at 23h59m59s")

    // 24h 00m 01s later -> fires!
    now = now.addingTimeInterval(2)
    let secondTask = reloaded.checkIfDue()
    expect(secondTask != nil, "checkIfDue() fires at 24h00m01s")
    await secondTask?.value
    expect(transport.fetchCount == 2, "transport fetched second time after 24h")

    // Up-to-date case (current == latest)
    let upToDateUpdater = AutoUpdater(
        currentVersionString: "1.4.0",
        isReleaseChannel: true,
        userDefaults: defaults,
        nowProvider: { now },
        transport: transport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {}
    )
    await upToDateUpdater.checkNow(userInitiated: true)?.value
    expect(
        upToDateUpdater.state == .upToDate(checkedAt: now, latestVersion: SemVer(1, 4, 0)),
        "equal version reports .upToDate"
    )
    expect(!upToDateUpdater.isUpdateBannerVisible, "banner hidden when up to date")

    // Dev build (0.0.0) skips checkIfDue() but still works on manual checkNow()
    let (devDefaults, devSuite) = makeEphemeralUserDefaults()
    defer { devDefaults.removePersistentDomain(forName: devSuite) }
    let devTransport = MockTransport(fetchHandler: { _ in release14 })
    let devUpdater = AutoUpdater(
        currentVersionString: "0.0.0",
        isReleaseChannel: false,
        userDefaults: devDefaults,
        nowProvider: { now },
        transport: devTransport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {}
    )
    expect(!devUpdater.isAutomaticCheckEnabled, "0.0.0 disables automatic daily checks")
    expect(devUpdater.checkIfDue() == nil, "0.0.0 checkIfDue() does not run")
    expect(devTransport.fetchCount == 0, "0.0.0 checkIfDue() makes 0 network calls")

    await devUpdater.checkNow(userInitiated: true)?.value
    expect(devTransport.fetchCount == 1, "0.0.0 manual checkNow() fetches latest release")
    expect(devUpdater.state == .available(release14), "0.0.0 manual checkNow() offers latest release")
    expect(devUpdater.isUpdateBannerVisible, "0.0.0 manual checkNow() makes update banner visible")

    // Versioned non-release build (isReleaseChannel == false) skips checkIfDue(), works on manual checkNow()
    let (nonRelDefaults, nonRelSuite) = makeEphemeralUserDefaults()
    defer { nonRelDefaults.removePersistentDomain(forName: nonRelSuite) }
    let nonRelTransport = MockTransport(fetchHandler: { _ in release14 })
    let nonRelUpdater = AutoUpdater(
        currentVersionString: "1.3.1",
        isReleaseChannel: false,
        userDefaults: nonRelDefaults,
        nowProvider: { now },
        transport: nonRelTransport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {}
    )
    expect(!nonRelUpdater.isAutomaticCheckEnabled, "versioned non-release build disables automatic daily checks")
    expect(nonRelUpdater.checkIfDue() == nil, "versioned non-release checkIfDue() does not run")
    expect(nonRelTransport.fetchCount == 0, "versioned non-release checkIfDue() makes 0 network calls")
    await nonRelUpdater.checkNow(userInitiated: true)?.value
    expect(nonRelTransport.fetchCount == 1 && nonRelUpdater.state == .available(release14),
           "versioned non-release manual checkNow() still fetches and surfaces release")

    // Busy guard (deterministic gate): active check is never interrupted by concurrent checkIfDue / checkNow
    let fetchStarted = AsyncGate()
    let releaseFetch = AsyncGate()
    let slowTransport = MockTransport(fetchHandler: { _ in
        fetchStarted.open()
        await releaseFetch.wait()
        return release14
    })
    let (busyDefaults, busySuite) = makeEphemeralUserDefaults()
    defer { busyDefaults.removePersistentDomain(forName: busySuite) }
    let busyUpdater = AutoUpdater(
        currentVersionString: "1.3.1",
        isReleaseChannel: true,
        userDefaults: busyDefaults,
        nowProvider: { now },
        transport: slowTransport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {}
    )
    let inFlight = busyUpdater.checkNow(userInitiated: true)
    await fetchStarted.wait()
    expect(busyUpdater.state == .checking, "state immediately transitions to .checking")
    expect(busyUpdater.checkIfDue() == nil, "checkIfDue() does not interrupt active check")
    expect(busyUpdater.checkNow(userInitiated: true) == nil, "checkNow() does not interrupt active check")
    releaseFetch.open()
    await inFlight?.value
    expect(slowTransport.fetchCount == 1, "only one fetch ran while busy")

    // Background error stays quiet, doesn't consume 24h window, AND backs off to avoid hammering
    let (errDefaults, errSuite) = makeEphemeralUserDefaults()
    defer { errDefaults.removePersistentDomain(forName: errSuite) }
    var errNow = Date(timeIntervalSince1970: 1_761_000_000)
    let failingTransport = MockTransport(fetchHandler: { _ in
        throw AutoUpdaterError.httpError(statusCode: 503, message: "Service Unavailable")
    })
    let errUpdater = AutoUpdater(
        currentVersionString: "1.3.1",
        isReleaseChannel: true,
        userDefaults: errDefaults,
        nowProvider: { errNow },
        transport: failingTransport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {}
    )
    await errUpdater.checkIfDue()?.value
    expect(errUpdater.state == .idle, "background check error does not pop .failed banner")
    expect(errUpdater.lastCheckedAt == nil, "background check error does not consume 24h throttle")
    expect(errUpdater.nextBackgroundRetryAt == errNow.addingTimeInterval(AutoUpdaterDefaults.defaultBackgroundErrorBackoffSeconds),
           "background check error records initial 15-minute backoff")
    expect(errUpdater.checkIfDue() == nil, "checkIfDue() respects background failure backoff")
    expect(failingTransport.fetchCount == 1, "backed-off checkIfDue() makes 0 extra network calls")

    // Advancing past 15-minute backoff allows retry; second failure doubles backoff to 30 minutes
    errNow = errNow.addingTimeInterval(AutoUpdaterDefaults.defaultBackgroundErrorBackoffSeconds + 1)
    await errUpdater.checkIfDue()?.value
    expect(failingTransport.fetchCount == 2, "checkIfDue() retries once backoff elapses")
    expect(errUpdater.nextBackgroundRetryAt == errNow.addingTimeInterval(AutoUpdaterDefaults.defaultBackgroundErrorBackoffSeconds * 2),
           "consecutive background error doubles backoff to 30 minutes")

    // Manual checkNow bypasses backoff and surfaces .failed
    await errUpdater.checkNow(userInitiated: true)?.value
    if case .failed(let msg, let rel) = errUpdater.state {
        expect(msg.contains("503") && rel == nil, "manual check error transitions to .failed")
    } else {
        expect(false, "expected .failed on manual check error, got \(errUpdater.state)")
    }
    expect(errUpdater.isUpdateBannerVisible, "manual check failure makes banner visible")

    // Rate-limited error honors explicit Retry-After / X-RateLimit-Reset backoff
    failingTransport.fetchHandler = { _ in
        throw AutoUpdaterError.rateLimited(statusCode: 403, retryAfter: 300, message: "GitHub API rate limit exceeded")
    }
    errNow = errNow.addingTimeInterval(10_000)
    await errUpdater.checkIfDue()?.value
    expect(errUpdater.nextBackgroundRetryAt == errNow.addingTimeInterval(300),
           "rateLimited error honors explicit 300s Retry-After backoff")
    errNow = errNow.addingTimeInterval(299)
    expect(errUpdater.checkIfDue() == nil, "checkIfDue() still throttled at 299s of 300s rate-limit backoff")
    errNow = errNow.addingTimeInterval(2)
    failingTransport.fetchHandler = { _ in release14 }
    await errUpdater.checkIfDue()?.value
    expect(errUpdater.nextBackgroundRetryAt == nil, "successful check clears background backoff")
    expect(errUpdater.state == .available(release14), "successful check after backoff surfaces available release")

    // Weak self across await: deinit is not blocked while checkNow is suspended
    do {
        let deinitFetchStarted = AsyncGate()
        let deinitReleaseFetch = AsyncGate()
        let deinitTransport = MockTransport(fetchHandler: { _ in
            deinitFetchStarted.open()
            await deinitReleaseFetch.wait()
            return release14
        })
        let (dDefaults, dSuite) = makeEphemeralUserDefaults()
        defer { dDefaults.removePersistentDomain(forName: dSuite) }
        weak var weakUpdater: AutoUpdater?
        var strongUpdater: AutoUpdater? = AutoUpdater(
            currentVersionString: "1.3.1",
            isReleaseChannel: true,
            userDefaults: dDefaults,
            transport: deinitTransport,
            verifier: MockVerifier(),
            installer: MockInstaller(),
            onTerminate: {}
        )
        weakUpdater = strongUpdater
        _ = strongUpdater?.checkNow(userInitiated: true)
        await deinitFetchStarted.wait()
        strongUpdater = nil
        expect(weakUpdater == nil, "AutoUpdater deinitializes cleanly while checkNow is suspended at await")
        deinitReleaseFetch.open()
    }

    // start() / stop() idempotency and wake notification scheduling (deterministic wait, no fixed sleep)
    let (schedDefaults, schedSuite) = makeEphemeralUserDefaults()
    defer { schedDefaults.removePersistentDomain(forName: schedSuite) }
    var schedNow = Date(timeIntervalSince1970: 1_765_000_000)
    let schedTransport = MockTransport(fetchHandler: { _ in release14 })
    let schedUpdater = AutoUpdater(
        currentVersionString: "1.3.1",
        isReleaseChannel: true,
        userDefaults: schedDefaults,
        nowProvider: { schedNow },
        transport: schedTransport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {}
    )
    schedUpdater.start()
    schedUpdater.start() // idempotent
    let firstFired = await waitUntil { schedTransport.fetchCount == 1 && !schedUpdater.isBusy }
    expect(firstFired && schedTransport.fetchCount == 1, "start() triggers initial due check once (idempotent)")

    // Advance past 24h and post wake notification -> triggers checkIfDue()
    schedNow = schedNow.addingTimeInterval(86_405)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    let wakeFired = await waitUntil { schedTransport.fetchCount == 2 && !schedUpdater.isBusy }
    expect(wakeFired && schedTransport.fetchCount == 2, "didWakeNotification triggers checkIfDue() after 24h")

    // After stop(), wake notification no longer triggers checks
    schedUpdater.stop()
    schedNow = schedNow.addingTimeInterval(86_405)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    for _ in 0..<5 {
        await Task.yield()
    }
    expect(schedTransport.fetchCount == 2, "stop() detaches wake notification observer")
}

@MainActor
private func testDismissSkipAndOpenReleasePage() async {
    print("4. dismissForSession, skipVersion persistence, manual checkNow override, and openReleasePage")

    let (defaults, suite) = makeEphemeralUserDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    let release14 = makeSampleRelease(version: SemVer(1, 4, 0))
    let release15 = makeSampleRelease(version: SemVer(1, 5, 0))
    let transport = MockTransport(fetchHandler: { _ in release14 })
    var openedURLs: [URL] = []

    let updater = AutoUpdater(
        currentVersionString: "1.3.1",
        isReleaseChannel: true,
        userDefaults: defaults,
        transport: transport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {},
        openURL: { openedURLs.append($0) }
    )

    await updater.checkNow(userInitiated: true)?.value
    expect(updater.isUpdateBannerVisible, "banner visible when .available(1.4.0)")
    expect(updater.availableRelease == release14, "availableRelease returns 1.4.0")

    // Dismiss for session
    updater.dismissForSession()
    expect(updater.dismissedForSessionVersion == SemVer(1, 4, 0), "dismissedForSessionVersion set")
    expect(!updater.isUpdateBannerVisible, "banner hidden after dismissForSession()")

    // Manual checkNow clears dismissal
    await updater.checkNow(userInitiated: true)?.value
    expect(updater.dismissedForSessionVersion == nil, "manual checkNow clears dismissedForSessionVersion")
    expect(updater.isUpdateBannerVisible, "banner visible again after manual checkNow")

    // Skip version persists across instances
    updater.skipVersion(SemVer(1, 4, 0))
    expect(!updater.isUpdateBannerVisible, "banner hidden immediately after skipVersion(1.4.0)")

    let nextSession = AutoUpdater(
        currentVersionString: "1.3.1",
        isReleaseChannel: true,
        userDefaults: defaults,
        transport: transport,
        verifier: MockVerifier(),
        installer: MockInstaller(),
        onTerminate: {},
        openURL: { openedURLs.append($0) }
    )
    expect(nextSession.skippedVersion == SemVer(1, 4, 0), "skippedVersion persisted across instances")

    // Automatic background check keeps skipped version hidden
    await nextSession.checkNow(userInitiated: false)?.value
    expect(nextSession.state == .available(release14), "state records available release")
    expect(!nextSession.isUpdateBannerVisible, "banner stays hidden for skipped version on automatic check")

    // Manual checkNow(userInitiated: true) re-surfaces skipped version
    await nextSession.checkNow(userInitiated: true)?.value
    expect(nextSession.skippedVersion == nil, "manual checkNow clears skip for surfaced version")
    expect(nextSession.isUpdateBannerVisible, "manual checkNow re-surfaces previously skipped version")

    // Skip 1.4.0 again, then release 1.5.0 arrives -> 1.5.0 is visible!
    nextSession.skipVersion(SemVer(1, 4, 0))
    transport.fetchHandler = { _ in release15 }
    await nextSession.checkNow(userInitiated: false)?.value
    expect(nextSession.isUpdateBannerVisible, "newer release 1.5.0 is NOT suppressed by skip of 1.4.0")

    // openReleasePage validates and opens URL
    let ok = nextSession.openReleasePage(release15)
    expect(ok && openedURLs.last == release15.releasePageURL, "openReleasePage opens validated GitHub URL")

    let evilRelease = UpdateRelease(
        version: SemVer(1, 5, 0),
        tagName: "v1.5.0",
        title: "Evil",
        releasePageURL: URL(string: "https://evil.example.com/phish")!,
        downloadURL: release15.downloadURL
    )
    expect(!nextSession.openReleasePage(evilRelease), "openReleasePage refuses untrusted release page URL")
}

@MainActor
private func testInstallPipelineAndCleanup(workspace: TempWorkspace) async {
    print("5. Full install pipeline transitions, failure paths, and temp cleanup")

    let appDir = workspace.root.appendingPathComponent("HermesUsage.app", isDirectory: true)
    try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)

    let release14 = makeSampleRelease(version: SemVer(1, 4, 0))

    // 5a. Happy path state transitions
    do {
        let (defaults, suite) = makeEphemeralUserDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = MockTransport(fetchHandler: { _ in release14 })
        let verifier = MockVerifier()
        let installer = MockInstaller()
        var terminated = false

        let updater = AutoUpdater(
            currentVersionString: "1.3.1",
            isReleaseChannel: true,
            bundleURL: appDir,
            userDefaults: defaults,
            transport: transport,
            verifier: verifier,
            installer: installer,
            onTerminate: { terminated = true }
        )

        var observedStates: [UpdateState] = []
        let cancellable = updater.$state.dropFirst().sink { observedStates.append($0) }
        defer { cancellable.cancel() }

        await updater.checkNow(userInitiated: true)?.value
        observedStates.removeAll()

        await updater.installAvailableUpdate()?.value

        expect(
            observedStates == [.downloading(release14), .verifying(release14), .installing(release14)],
            "exact state transitions: downloading -> verifying -> installing"
        )
        expect(transport.downloadCount == 1, "download called once")
        expect(verifier.verifyCount == 1, "verifier called once")
        expect(installer.launchCount == 1, "installer called once")
        expect(terminated, "onTerminate invoked after installer launch")

        if let dlDir = transport.lastDownloadDir {
            expect(!FileManager.default.fileExists(atPath: dlDir.path), "temp download dir cleaned up after verification")
        } else {
            expect(false, "expected lastDownloadDir to be recorded")
        }
        if let verified = installer.lastVerifiedUpdate {
            expect(FileManager.default.fileExists(atPath: verified.stagingRootURL.path), "staging root handed off to installer")
            try? FileManager.default.removeItem(at: verified.stagingRootURL)
        }
    }

    // 5b. Non-writable target fails pre-flight BEFORE downloading
    do {
        let (defaults, suite) = makeEphemeralUserDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = MockTransport(fetchHandler: { _ in release14 })
        let installer = MockInstaller()
        installer.canInstallResult = .failure(.cannotInstallInPlace(reason: "Read-only DMG volume"))
        var terminated = false

        let updater = AutoUpdater(
            currentVersionString: "1.3.1",
            isReleaseChannel: true,
            bundleURL: appDir,
            userDefaults: defaults,
            transport: transport,
            verifier: MockVerifier(),
            installer: installer,
            onTerminate: { terminated = true }
        )
        await updater.checkNow(userInitiated: true)?.value
        let task = updater.installAvailableUpdate()
        expect(task == nil, "pre-flight failure returns nil synchronously")
        expect(transport.downloadCount == 0, "does not download when target is not writable")
        expect(!terminated, "does not terminate on pre-flight failure")
        expect(
            updater.state == .failed(message: "Read-only DMG volume", release: release14),
            "transitions to .failed preserving release for Open Release Page fallback"
        )
    }

    // 5c. Download digest mismatch fails cleanly and removes temp download dir
    do {
        let (defaults, suite) = makeEphemeralUserDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = MockTransport(
            fetchHandler: { _ in release14 },
            downloadHandler: { _, _, _, dir in
                try Data("corrupt".utf8).write(to: dir.appendingPathComponent("partial.zip"))
                throw AutoUpdaterError.digestMismatch(expected: "aaa", actual: "bbb")
            }
        )
        var terminated = false
        let updater = AutoUpdater(
            currentVersionString: "1.3.1",
            isReleaseChannel: true,
            bundleURL: appDir,
            userDefaults: defaults,
            transport: transport,
            verifier: MockVerifier(),
            installer: MockInstaller(),
            onTerminate: { terminated = true }
        )
        await updater.checkNow(userInitiated: true)?.value
        await updater.installAvailableUpdate()?.value

        expect(!terminated, "does not terminate on digest mismatch")
        if case .failed(let msg, let rel) = updater.state {
            expect(msg.contains("SHA-256") && rel == release14, "reports SHA-256 failure with release")
        } else {
            expect(false, "expected .failed on digest mismatch")
        }
        if let dlDir = transport.lastDownloadDir {
            expect(!FileManager.default.fileExists(atPath: dlDir.path), "download temp dir cleaned up on download error")
        }
    }

    // 5d. Verifier failure fails cleanly and removes temp download dir
    do {
        let (defaults, suite) = makeEphemeralUserDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = MockTransport(fetchHandler: { _ in release14 })
        let verifier = MockVerifier(verifyHandler: { _, _, _ in
            throw AutoUpdaterError.gatekeeperRejected("rejected by spctl")
        })
        var terminated = false
        let updater = AutoUpdater(
            currentVersionString: "1.3.1",
            isReleaseChannel: true,
            bundleURL: appDir,
            userDefaults: defaults,
            transport: transport,
            verifier: verifier,
            installer: MockInstaller(),
            onTerminate: { terminated = true }
        )
        await updater.checkNow(userInitiated: true)?.value
        await updater.installAvailableUpdate()?.value

        expect(!terminated, "does not terminate on verifier failure")
        if case .failed(let msg, let rel) = updater.state {
            expect(msg.contains("Gatekeeper") && rel == release14, "reports Gatekeeper failure with release")
        } else {
            expect(false, "expected .failed on verifier failure")
        }
        if let dlDir = transport.lastDownloadDir {
            expect(!FileManager.default.fileExists(atPath: dlDir.path), "download temp dir cleaned up on verifier failure")
        }

        // Dismissing failure banner hides it; retrying install clears dismissedForSessionVersion so retry failures are visible!
        updater.dismissForSession()
        expect(!updater.isUpdateBannerVisible, "dismissForSession hides .failed banner")
        expect(updater.dismissedForSessionVersion == release14.version, "dismissForSession records dismissedForSessionVersion")

        await updater.installAvailableUpdate()?.value
        expect(updater.dismissedForSessionVersion == nil, "retry installAvailableUpdate clears matching dismissedForSessionVersion")
        expect(updater.isUpdateBannerVisible, "retry failure remains visible in popover after earlier dismissal")
    }

    // 5e. Installer launch failure cleans up BOTH download dir AND verified staging root
    do {
        let (defaults, suite) = makeEphemeralUserDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = MockTransport(fetchHandler: { _ in release14 })
        let verifier = MockVerifier()
        let installer = MockInstaller()
        installer.launchHandler = { _, _, _ in
            throw AutoUpdaterError.installLaunchFailed("spawn failed")
        }
        var terminated = false

        let updater = AutoUpdater(
            currentVersionString: "1.3.1",
            isReleaseChannel: true,
            bundleURL: appDir,
            userDefaults: defaults,
            transport: transport,
            verifier: verifier,
            installer: installer,
            onTerminate: { terminated = true }
        )
        await updater.checkNow(userInitiated: true)?.value
        await updater.installAvailableUpdate()?.value

        expect(!terminated, "does not terminate when installer launch fails")
        if case .failed(let msg, let rel) = updater.state {
            expect(msg.contains("spawn failed") && rel == release14, "reports installer launch failure")
        } else {
            expect(false, "expected .failed on installer launch failure")
        }
        if let staged = installer.lastVerifiedUpdate {
            expect(
                !FileManager.default.fileExists(atPath: staged.stagingRootURL.path),
                "verified staging root cleaned up when installer launch fails"
            )
        } else {
            expect(false, "expected installer to receive verified update")
        }
    }
}

@MainActor
private func testInstallerPreflightAndHelperArgs(workspace: TempWorkspace) {
    print("6. LiveUpdateInstaller.canInstallInPlace & buildInstallHelperArguments")

    let installer = LiveUpdateInstaller()

    // Valid writable .app
    let writableParent = workspace.root.appendingPathComponent("WritableApps", isDirectory: true)
    let validApp = writableParent.appendingPathComponent("HermesUsage.app", isDirectory: true)
    try? FileManager.default.createDirectory(at: validApp, withIntermediateDirectories: true)
    if case .success = installer.canInstallInPlace(targetBundleURL: validApp) {
        expect(true, "accepts valid writable .app directory")
    } else {
        expect(false, "should accept valid writable .app directory")
    }

    // Non-.app directory
    let nonApp = writableParent.appendingPathComponent("HermesUsage", isDirectory: true)
    try? FileManager.default.createDirectory(at: nonApp, withIntermediateDirectories: true)
    if case .failure(.cannotInstallInPlace) = installer.canInstallInPlace(targetBundleURL: nonApp) {
        expect(true, "rejects non-.app directory")
    } else {
        expect(false, "should reject non-.app directory")
    }

    // Symlink .app
    let symlinkApp = writableParent.appendingPathComponent("Symlink.app", isDirectory: true)
    try? FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: validApp)
    if case .failure(.cannotInstallInPlace) = installer.canInstallInPlace(targetBundleURL: symlinkApp) {
        expect(true, "rejects symlink .app bundle")
    } else {
        expect(false, "should reject symlink .app bundle")
    }

    // Read-only parent directory (0500)
    let readOnlyParent = workspace.root.appendingPathComponent("ReadOnlyApps", isDirectory: true)
    let readOnlyApp = readOnlyParent.appendingPathComponent("HermesUsage.app", isDirectory: true)
    try? FileManager.default.createDirectory(at: readOnlyApp, withIntermediateDirectories: true)
    _ = Darwin.chmod(readOnlyParent.path, 0o500)
    defer { _ = Darwin.chmod(readOnlyParent.path, 0o700) }
    if geteuid() != 0 {
        if case .failure(.cannotInstallInPlace) = installer.canInstallInPlace(targetBundleURL: readOnlyApp) {
            expect(true, "rejects .app inside read-only parent directory")
        } else {
            expect(false, "should reject .app inside read-only parent directory")
        }
    }

    // AppTranslocation path rejected
    let translocated = URL(fileURLWithPath: "/private/var/folders/xx/yy/T/AppTranslocation/1234/d/HermesUsage.app")
    if case .failure(.cannotInstallInPlace(let reason)) = installer.canInstallInPlace(targetBundleURL: translocated) {
        expect(reason.contains("Applications"), "rejects AppTranslocation path with clear guidance")
    } else {
        expect(false, "should reject AppTranslocation path")
    }

    // buildInstallHelperArguments: zero path interpolation even with hostile shell metacharacters
    let hostileTarget = URL(fileURLWithPath: "/tmp/dir' \"$(touch /tmp/pwned)\" ;`id`/HermesUsage.app")
    let hostileStaged = URL(fileURLWithPath: "/tmp/stage' $HOME/HermesUsage.app")
    let hostileRoot = URL(fileURLWithPath: "/tmp/stage' $HOME")
    let args = LiveUpdateInstaller.buildInstallHelperArguments(
        pid: 4242,
        targetAppURL: hostileTarget,
        stagedAppURL: hostileStaged,
        stagingRootURL: hostileRoot
    )

    expect(args.count == 7, "helper args have exact count 7")
    expect(args[0] == "-c", "arg[0] is -c")
    expect(args[1] == LiveUpdateInstaller.installHelperScript, "arg[1] is exact static helper script")
    expect(args[2] == "--", "arg[2] is --")
    expect(args[3] == "4242", "arg[3] ($1) is PID")
    expect(args[4] == hostileTarget.path, "arg[4] ($2) is target path")
    expect(args[5] == hostileStaged.path, "arg[5] ($3) is staged path")
    expect(args[6] == hostileRoot.path, "arg[6] ($4) is staging root")

    let script = args[1]
    expect(!script.contains("pwned"), "static script never interpolates target path")
    expect(!script.contains("4242"), "static script never interpolates PID")
    expect(script.contains("PID=\"$1\"") && script.contains("TARGET=\"$2\"") && script.contains("STAGED=\"$3\"") && script.contains("STAGING_ROOT=\"$4\""),
           "script binds strictly from positional $1..$4")
    expect(script.contains("trap '' HUP INT TERM"), "script protects against HUP, INT, and TERM signals")
    expect(script.contains("renamex_np") && script.contains("RENAME_SWAP") && script.contains("/usr/bin/mktemp -d"),
           "script stages into unique sibling dir and swaps atomically via renamex_np(RENAME_SWAP)")
    expect(script.contains("/bin/mv -- \"$BACKUP_APP\" \"$TARGET\""), "script restores backup on failure")
    expect(script.contains("/bin/rm -rf -- \"$STAGING_ROOT\"") && script.contains("/usr/bin/dirname -- \"$TARGET\"") && script.contains("/usr/bin/basename -- \"$TARGET\""),
           "script uses -- terminators for rm, dirname, and basename")
    expect(script.contains("on run argv") && script.contains("item 1 of argv") && script.contains("item 2 of argv"),
           "Finder osascript fallback passes paths strictly via argv with zero interpolation")
    expect(script.contains("/usr/bin/xattr -dr com.apple.quarantine -- \"$TARGET\""), "script clears quarantine xattr with -- terminator")
    expect(script.contains("/usr/bin/open \"$TARGET\""), "script relaunches app via cleanup trap on both success and failure")
    expect(script.contains("trap cleanup EXIT"), "script cleans up and relaunches on exit")
    expect(script.contains("exit 7"), "script aborts cleanly when old PID does not exit within wait window")

    // Verify helper script passes strict /bin/sh -n syntax validation
    do {
        let scriptFile = workspace.root.appendingPathComponent("helper-syntax-check.sh")
        try LiveUpdateInstaller.installHelperScript.write(to: scriptFile, atomically: true, encoding: .utf8)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-n", scriptFile.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        expect(proc.terminationStatus == 0, "installHelperScript passes /bin/sh -n syntax check")
    } catch {
        expect(false, "failed to run /bin/sh -n syntax check: \(error)")
    }

    // 6b. Execute installHelperScript against real temp mock bundles (HERMES_USAGE_TEST_NO_OPEN=1)
    do {
        // Obtain a guaranteed-dead PID by spawning and reaping /usr/bin/true
        let deadProc = Process()
        deadProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try deadProc.run()
        deadProc.waitUntilExit()
        let deadPID = deadProc.processIdentifier

        let installRoot = workspace.root.appendingPathComponent("HelperExecHappy", isDirectory: true)
        let targetApp = try createSyntheticApp(in: installRoot, appName: "HermesUsage.app", shortVersion: "1.3.1")
        try Data("v1".utf8).write(to: targetApp.appendingPathComponent("Contents/marker.txt"))

        let stagingRoot = workspace.root.appendingPathComponent("HelperExecStage", isDirectory: true)
        let stagedApp = try createSyntheticApp(in: stagingRoot, appName: "HermesUsage.app", shortVersion: "1.4.0")
        try Data("v2".utf8).write(to: stagedApp.appendingPathComponent("Contents/marker.txt"))

        let helperProc = Process()
        helperProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        helperProc.arguments = LiveUpdateInstaller.buildInstallHelperArguments(
            pid: deadPID,
            targetAppURL: targetApp,
            stagedAppURL: stagedApp,
            stagingRootURL: stagingRoot
        )
        var env = ProcessInfo.processInfo.environment
        env["HERMES_USAGE_TEST_NO_OPEN"] = "1"
        helperProc.environment = env
        let errPipe = Pipe()
        helperProc.standardOutput = FileHandle.nullDevice
        helperProc.standardError = errPipe
        try helperProc.run()
        helperProc.waitUntilExit()
        let helperLog = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        expect(helperProc.terminationStatus == 0, "installHelperScript happy path exits 0 (\(helperLog.trimmingCharacters(in: .whitespacesAndNewlines)))")
        let markerAfter = try? String(contentsOf: targetApp.appendingPathComponent("Contents/marker.txt"), encoding: .utf8)
        expect(markerAfter == "v2", "installHelperScript atomically replaced target bundle with staged bundle")
        expect(!FileManager.default.fileExists(atPath: stagingRoot.path), "installHelperScript cleaned up stagingRoot")
        let remainingEntries = (try? FileManager.default.contentsOfDirectory(atPath: installRoot.path)) ?? []
        expect(remainingEntries == ["HermesUsage.app"], "no stray sibling temp/backup dirs left in parent directory (got \(remainingEntries))")
    } catch {
        expect(false, "installHelperScript happy-path execution test failed: \(error)")
    }

    // 6c. Live PID still running past wait window -> aborts cleanly (exit 7) without overwriting target
    do {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["10"]
        try sleeper.run()
        defer {
            sleeper.terminate()
            sleeper.waitUntilExit()
        }

        let liveRoot = workspace.root.appendingPathComponent("HelperExecLivePID", isDirectory: true)
        let targetApp = try createSyntheticApp(in: liveRoot, appName: "HermesUsage.app", shortVersion: "1.3.1")
        try Data("v1-live".utf8).write(to: targetApp.appendingPathComponent("Contents/marker.txt"))

        let stagingRoot = workspace.root.appendingPathComponent("HelperExecLiveStage", isDirectory: true)
        let stagedApp = try createSyntheticApp(in: stagingRoot, appName: "HermesUsage.app", shortVersion: "1.4.0")
        try Data("v2-new".utf8).write(to: stagedApp.appendingPathComponent("Contents/marker.txt"))

        let helperProc = Process()
        helperProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        helperProc.arguments = LiveUpdateInstaller.buildInstallHelperArguments(
            pid: sleeper.processIdentifier,
            targetAppURL: targetApp,
            stagedAppURL: stagedApp,
            stagingRootURL: stagingRoot
        )
        var env = ProcessInfo.processInfo.environment
        env["HERMES_USAGE_TEST_NO_OPEN"] = "1"
        env["HERMES_USAGE_INSTALLER_WAIT_STEPS"] = "2"
        helperProc.environment = env
        helperProc.standardOutput = FileHandle.nullDevice
        helperProc.standardError = FileHandle.nullDevice
        try helperProc.run()
        helperProc.waitUntilExit()

        expect(helperProc.terminationStatus == 7, "installHelperScript exits 7 when old PID does not terminate")
        let markerAfter = try? String(contentsOf: targetApp.appendingPathComponent("Contents/marker.txt"), encoding: .utf8)
        expect(markerAfter == "v1-live", "live running app bundle is NOT overwritten when PID wait times out")
    } catch {
        expect(false, "installHelperScript live-PID abort test failed: \(error)")
    }

    // 6d. Symlink target rejected by installHelperScript (exit 3)
    do {
        let symRoot = workspace.root.appendingPathComponent("HelperExecSymlink", isDirectory: true)
        let realApp = try createSyntheticApp(in: symRoot, appName: "Real.app", shortVersion: "1.3.1")
        let linkApp = symRoot.appendingPathComponent("HermesUsage.app")
        try FileManager.default.createSymbolicLink(at: linkApp, withDestinationURL: realApp)
        let stagingRoot = workspace.root.appendingPathComponent("HelperExecSymStage", isDirectory: true)
        let stagedApp = try createSyntheticApp(in: stagingRoot, appName: "HermesUsage.app", shortVersion: "1.4.0")

        let helperProc = Process()
        helperProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        helperProc.arguments = LiveUpdateInstaller.buildInstallHelperArguments(
            pid: 999_999,
            targetAppURL: linkApp,
            stagedAppURL: stagedApp,
            stagingRootURL: stagingRoot
        )
        var env = ProcessInfo.processInfo.environment
        env["HERMES_USAGE_TEST_NO_OPEN"] = "1"
        helperProc.environment = env
        helperProc.standardOutput = FileHandle.nullDevice
        helperProc.standardError = FileHandle.nullDevice
        try helperProc.run()
        helperProc.waitUntilExit()
        expect(helperProc.terminationStatus == 3, "installHelperScript rejects symlink target with exit 3")
    } catch {
        expect(false, "installHelperScript symlink rejection test failed: \(error)")
    }
}

@MainActor
private func testLiveUpdateVerifierWithRealZips(workspace: TempWorkspace) async {
    print("7. LiveUpdateVerifier real ditto zip extraction, bundle inspection, and Team ID pinning")

    let verifier = LiveUpdateVerifier()

    // 7a. Valid zip containing matching HermesUsage.app
    do {
        let src = workspace.root.appendingPathComponent("valid-src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let app = try createSyntheticApp(in: src, bundleID: "ca.andrehugo.hermes-usage", shortVersion: "1.4.0")
        let zip = workspace.root.appendingPathComponent("valid.zip")
        try createZipWithDitto(sourceDirectory: app, destinationZip: zip)

        let stage = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-valid")
        defer { try? FileManager.default.removeItem(at: stage) }

        var st = stat()
        expect(Darwin.lstat(stage.path, &st) == 0 && (st.st_mode & 0o777) == 0o700, "private staging dir has 0700 permissions")

        let inspected = try await verifier.extractAndInspectBundle(
            zipURL: zip,
            expectedVersion: SemVer(1, 4, 0),
            stagingRoot: stage
        )
        expect(inspected.bundleIdentifier == "ca.andrehugo.hermes-usage", "valid zip bundle ID verified")
        expect(inspected.version == SemVer(1, 4, 0), "valid zip version verified")
    } catch {
        expect(false, "valid zip inspection should succeed: \(error)")
    }

    // 7b. Missing HermesUsage.app inside zip
    do {
        let src = workspace.root.appendingPathComponent("missing-src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        _ = try createSyntheticApp(in: src, appName: "Other.app", bundleID: "ca.andrehugo.hermes-usage", shortVersion: "1.4.0")
        let zip = workspace.root.appendingPathComponent("missing.zip")
        try createZipOfDirectoryContents(directory: src, destinationZip: zip)

        let stage = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-missing")
        defer { try? FileManager.default.removeItem(at: stage) }

        do {
            _ = try await verifier.extractAndInspectBundle(
                zipURL: zip,
                expectedVersion: SemVer(1, 4, 0),
                stagingRoot: stage
            )
            expect(false, "missing HermesUsage.app should throw")
        } catch let err as AutoUpdaterError {
            if case .invalidBundle = err {
                expect(true, "rejects zip missing HermesUsage.app")
            } else {
                expect(false, "expected invalidBundle, got \(err)")
            }
        }
    } catch {
        expect(false, "missing-app test setup failed: \(error)")
    }

    // 7c. Symlink HermesUsage.app rejected
    do {
        let stage = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-symlink")
        defer { try? FileManager.default.removeItem(at: stage) }
        let target = try createSyntheticApp(in: workspace.root, appName: "RealTarget.app")
        try FileManager.default.createSymbolicLink(
            at: stage.appendingPathComponent("HermesUsage.app"),
            withDestinationURL: target
        )
        do {
            _ = try verifier.inspectExtractedBundle(in: stage, expectedVersion: SemVer(1, 4, 0))
            expect(false, "symlink HermesUsage.app should throw")
        } catch let err as AutoUpdaterError {
            if case .invalidBundle(let msg) = err {
                expect(msg.contains("symbolic link"), "rejects symlink HermesUsage.app")
            } else {
                expect(false, "expected invalidBundle, got \(err)")
            }
        }
    } catch {
        expect(false, "symlink test setup failed: \(error)")
    }

    // 7c-2. Symlinked Contents/ and symlinked Contents/Info.plist rejected
    do {
        let stageContentsSym = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-contents-sym")
        defer { try? FileManager.default.removeItem(at: stageContentsSym) }
        let outsideContents = workspace.root.appendingPathComponent("OutsideContents", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideContents, withIntermediateDirectories: true)
        let appDir = stageContentsSym.appendingPathComponent("HermesUsage.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: appDir.appendingPathComponent("Contents"),
            withDestinationURL: outsideContents
        )
        do {
            _ = try verifier.inspectExtractedBundle(in: stageContentsSym, expectedVersion: SemVer(1, 4, 0))
            expect(false, "symlinked Contents/ should throw")
        } catch let err as AutoUpdaterError {
            if case .invalidBundle = err {
                expect(true, "rejects symlinked Contents/ directory")
            } else {
                expect(false, "expected invalidBundle for symlinked Contents/, got \(err)")
            }
        }

        let stagePlistSym = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-plist-sym")
        defer { try? FileManager.default.removeItem(at: stagePlistSym) }
        let appDir2 = stagePlistSym.appendingPathComponent("HermesUsage.app", isDirectory: true)
        let contentsDir2 = appDir2.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir2, withIntermediateDirectories: true)
        let outsidePlist = workspace.root.appendingPathComponent("outside-Info.plist")
        try Data("<plist/>".utf8).write(to: outsidePlist)
        try FileManager.default.createSymbolicLink(
            at: contentsDir2.appendingPathComponent("Info.plist"),
            withDestinationURL: outsidePlist
        )
        do {
            _ = try verifier.inspectExtractedBundle(in: stagePlistSym, expectedVersion: SemVer(1, 4, 0))
            expect(false, "symlinked Contents/Info.plist should throw")
        } catch let err as AutoUpdaterError {
            if case .invalidBundle = err {
                expect(true, "rejects symlinked Contents/Info.plist")
            } else {
                expect(false, "expected invalidBundle for symlinked Info.plist, got \(err)")
            }
        }
    } catch {
        expect(false, "symlinked Contents/Info.plist setup failed: \(error)")
    }

    // 7d. Wrong CFBundleIdentifier rejected
    do {
        let src = workspace.root.appendingPathComponent("wrong-id-src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let app = try createSyntheticApp(in: src, bundleID: "com.evil.spoof", shortVersion: "1.4.0")
        let zip = workspace.root.appendingPathComponent("wrong-id.zip")
        try createZipWithDitto(sourceDirectory: app, destinationZip: zip)

        let stage = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-wrongid")
        defer { try? FileManager.default.removeItem(at: stage) }

        do {
            _ = try await verifier.extractAndInspectBundle(
                zipURL: zip,
                expectedVersion: SemVer(1, 4, 0),
                stagingRoot: stage
            )
            expect(false, "wrong bundle ID should throw")
        } catch let err as AutoUpdaterError {
            expect(
                err == .bundleIdentifierMismatch(expected: "ca.andrehugo.hermes-usage", actual: "com.evil.spoof"),
                "rejects wrong CFBundleIdentifier"
            )
        }
    } catch {
        expect(false, "wrong-id test setup failed: \(error)")
    }

    // 7e. Mismatched version rejected
    do {
        let src = workspace.root.appendingPathComponent("wrong-ver-src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let app = try createSyntheticApp(in: src, bundleID: "ca.andrehugo.hermes-usage", shortVersion: "1.3.9")
        let zip = workspace.root.appendingPathComponent("wrong-ver.zip")
        try createZipWithDitto(sourceDirectory: app, destinationZip: zip)

        let stage = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-wrongver")
        defer { try? FileManager.default.removeItem(at: stage) }

        do {
            _ = try await verifier.extractAndInspectBundle(
                zipURL: zip,
                expectedVersion: SemVer(1, 4, 0),
                stagingRoot: stage
            )
            expect(false, "mismatched version should throw")
        } catch let err as AutoUpdaterError {
            expect(
                err == .versionMismatch(expected: SemVer(1, 4, 0), actual: "1.3.9"),
                "rejects mismatched CFBundleShortVersionString"
            )
        }
    } catch {
        expect(false, "wrong-ver test setup failed: \(error)")
    }

    // 7f. Full LiveUpdateVerifier.verify() rejects unsigned synthetic app at codesign (self-contained zip, no 7a order dependency)
    do {
        let src = workspace.root.appendingPathComponent("unsigned-7f-src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let app = try createSyntheticApp(in: src, bundleID: "ca.andrehugo.hermes-usage", shortVersion: "1.4.0")
        let zip = workspace.root.appendingPathComponent("unsigned-7f.zip")
        try createZipWithDitto(sourceDirectory: app, destinationZip: zip)
        let release = makeSampleRelease(version: SemVer(1, 4, 0))
        do {
            _ = try await verifier.verify(
                zipURL: zip,
                expectedRelease: release,
                runningAppURL: workspace.root
            )
            expect(false, "unsigned synthetic app should fail codesign")
        } catch let err as AutoUpdaterError {
            if case .codeSignatureInvalid = err {
                expect(true, "full LiveUpdateVerifier.verify rejects unsigned bundle at codesign")
            } else {
                expect(false, "expected codeSignatureInvalid, got \(err)")
            }
        }
    } catch {
        expect(false, "full verify test failed unexpectedly: \(error)")
    }

    // 7g. TeamIdentifier & Authority parsing from codesign -dvv output, plus spctl output verification
    let signedCodesignOutput = """
    Executable=/Applications/HermesUsage.app/Contents/MacOS/HermesUsage
    Identifier=ca.andrehugo.hermes-usage
    Format=app bundle with Mach-O thin (arm64)
    Authority=Developer ID Application: Andre Hugo (ABCDE12345)
    Authority=Developer ID Certification Authority
    Authority=Apple Root CA
    Timestamp=Dec 10, 2026 at 12:00:00
    TeamIdentifier=ABCDE12345
    """
    expect(
        LiveUpdateVerifier.parseTeamIdentifier(fromCodesignOutput: signedCodesignOutput) == "ABCDE12345",
        "parses TeamIdentifier from codesign -dvv output"
    )
    expect(
        LiveUpdateVerifier.hasDeveloperIDApplicationAuthority(inCodesignOutput: signedCodesignOutput),
        "recognizes Developer ID Application authority"
    )

    let adHocCodesignOutput = """
    Executable=/tmp/HermesUsage.app/Contents/MacOS/HermesUsage
    Identifier=ca.andrehugo.hermes-usage
    Signature=adhoc
    TeamIdentifier=not set
    """
    expect(
        LiveUpdateVerifier.parseTeamIdentifier(fromCodesignOutput: adHocCodesignOutput) == nil,
        "returns nil for TeamIdentifier=not set (ad-hoc build)"
    )
    expect(
        !LiveUpdateVerifier.hasDeveloperIDApplicationAuthority(inCodesignOutput: adHocCodesignOutput),
        "rejects ad-hoc output lacking Developer ID Application authority"
    )
    expect(
        !LiveUpdateVerifier.hasDeveloperIDApplicationAuthority(inCodesignOutput: "Authority=Apple Development: Dev (ABCDE12345)\n"),
        "rejects non-Developer-ID authority (Apple Development)"
    )
    expect(
        LiveUpdateVerifier.parseTeamIdentifier(fromCodesignOutput: "TeamIdentifier=   \n") == nil,
        "returns nil for blank TeamIdentifier"
    )
    expect(
        LiveUpdateVerifier.parseTeamIdentifier(fromCodesignOutput: "Identifier=foo\n") == nil,
        "returns nil when TeamIdentifier line absent"
    )

    // spctl output parser: must explicitly show accepted and NOT assessments disabled
    expect(
        LiveUpdateVerifier.isGatekeeperOutputAccepted("/tmp/HermesUsage.app: accepted\nsource=Notarized Developer ID\norigin=Developer ID Application: Andre Hugo (ABCDE12345)\n"),
        "accepts genuine spctl accepted output"
    )
    expect(
        !LiveUpdateVerifier.isGatekeeperOutputAccepted("/tmp/HermesUsage.app: accepted (assessments disabled)\n"),
        "rejects spctl output with assessments disabled"
    )
    expect(
        !LiveUpdateVerifier.isGatekeeperOutputAccepted("assessments disabled\n"),
        "rejects bare assessments disabled spctl output"
    )
    expect(
        !LiveUpdateVerifier.isGatekeeperOutputAccepted("/tmp/HermesUsage.app: rejected\nsource=no usable signature\n"),
        "rejects spctl rejected output"
    )
    expect(
        !LiveUpdateVerifier.isGatekeeperOutputAccepted(""),
        "rejects empty spctl output"
    )

    // HermesUsageExpectedTeamID Info.plist reader
    do {
        let teamAppDir = workspace.root.appendingPathComponent("TeamPinned.app", isDirectory: true)
        let contents = teamAppDir.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "ca.andrehugo.hermes-usage",
            AutoUpdaterDefaults.expectedTeamIDInfoPlistKey: "RB4QV9W52C",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        expect(
            LiveUpdateVerifier.readExpectedTeamIdentifier(fromBundleAt: teamAppDir) == "RB4QV9W52C",
            "reads HermesUsageExpectedTeamID from bundle Info.plist"
        )
        expect(
            LiveUpdateVerifier.readExpectedTeamIdentifier(fromBundleAt: workspace.root) == nil,
            "returns nil when Info.plist is absent"
        )
    } catch {
        expect(false, "expected team ID plist test failed: \(error)")
    }

    // 7h. Fail-closed Team ID pinning policy matrix
    do {
        let pinned = try LiveUpdateVerifier.verifyTeamIdentifierPinning(
            extractedTeamID: "ABCDE12345",
            runningTeamID: "ABCDE12345"
        )
        expect(pinned == "ABCDE12345", "matching Team IDs pass pinning")

        let pinnedViaPlist = try LiveUpdateVerifier.verifyTeamIdentifierPinning(
            extractedTeamID: "ABCDE12345",
            runningTeamID: nil,
            expectedTeamID: "ABCDE12345"
        )
        expect(pinnedViaPlist == "ABCDE12345", "ad-hoc running app passes when expectedTeamID matches extracted Team ID")

        let optInUnpinned = try LiveUpdateVerifier.verifyTeamIdentifierPinning(
            extractedTeamID: "ABCDE12345",
            runningTeamID: nil,
            expectedTeamID: nil,
            allowUnpinned: true
        )
        expect(optInUnpinned == "ABCDE12345", "explicit allowUnpinned opt-in permits unpinned test case")
    } catch {
        expect(false, "valid Team ID cases should not throw: \(error)")
    }

    do {
        _ = try LiveUpdateVerifier.verifyTeamIdentifierPinning(
            extractedTeamID: "ABCDE12345",
            runningTeamID: nil
        )
        expect(false, "unpinned ad-hoc running app without expectedTeamID must fail closed")
    } catch let err as AutoUpdaterError {
        expect(err == .unpinnedTeamIdentifier, "fails closed with unpinnedTeamIdentifier when neither running nor expected Team ID is set")
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    do {
        _ = try LiveUpdateVerifier.verifyTeamIdentifierPinning(
            extractedTeamID: "EVIL999999",
            runningTeamID: nil,
            expectedTeamID: "ABCDE12345"
        )
        expect(false, "mismatched expectedTeamID should throw")
    } catch let err as AutoUpdaterError {
        expect(err == .teamIdentifierMismatch(expected: "ABCDE12345", actual: "EVIL999999"),
               "rejects extracted Team ID mismatching expectedTeamID")
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    do {
        _ = try LiveUpdateVerifier.verifyTeamIdentifierPinning(
            extractedTeamID: nil,
            runningTeamID: nil
        )
        expect(false, "missing extracted Team ID should throw")
    } catch let err as AutoUpdaterError {
        expect(err == .missingTeamIdentifier, "rejects missing extracted Team ID even on ad-hoc running build")
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    do {
        _ = try LiveUpdateVerifier.verifyTeamIdentifierPinning(
            extractedTeamID: "EVIL999999",
            runningTeamID: "ABCDE12345"
        )
        expect(false, "mismatched Team ID should throw")
    } catch let err as AutoUpdaterError {
        expect(
            err == .teamIdentifierMismatch(expected: "ABCDE12345", actual: "EVIL999999"),
            "rejects mismatched Team ID against signed running build"
        )
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    // 7i. Pre-extraction zip bomb guard (uncompressed size cap & entry count cap)
    expect(
        LiveUpdateVerifier.parseUnzipSummary("5 files, 337 bytes uncompressed, 185 bytes compressed:  45.1%\n")
            == ZipArchiveSummary(entryCount: 5, uncompressedBytes: 337),
        "parseUnzipSummary parses plural files line"
    )
    expect(
        LiveUpdateVerifier.parseUnzipSummary("1 file, 1 bytes uncompressed, 1 bytes compressed:  0.0%\n")
            == ZipArchiveSummary(entryCount: 1, uncompressedBytes: 1),
        "parseUnzipSummary parses singular file line"
    )
    expect(
        LiveUpdateVerifier.parseUnzipSummary("invalid output") == nil,
        "parseUnzipSummary returns nil on unparseable output"
    )

    do {
        let bombSrc = workspace.root.appendingPathComponent("zip-bomb-src", isDirectory: true)
        let app = try createSyntheticApp(in: bombSrc, shortVersion: "1.4.0")
        // Write 8 KiB of compressible zeros
        try Data(repeating: 0, count: 8192).write(to: app.appendingPathComponent("Contents/big.bin"))
        let bombZip = workspace.root.appendingPathComponent("zip-bomb.zip")
        try createZipWithDitto(sourceDirectory: app, destinationZip: bombZip)

        let tightSizeVerifier = LiveUpdateVerifier(maxExtractedBytes: 1024, maxArchiveEntries: 100)
        let stageSize = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-sizecap")
        defer { try? FileManager.default.removeItem(at: stageSize) }
        do {
            _ = try await tightSizeVerifier.extractAndInspectBundle(
                zipURL: bombZip,
                expectedVersion: SemVer(1, 4, 0),
                stagingRoot: stageSize
            )
            expect(false, "zip exceeding maxExtractedBytes should throw")
        } catch let err as AutoUpdaterError {
            if case .extractionFailed(let detail) = err {
                expect(detail.contains("exceeds safety limit"), "rejects oversized uncompressed zip before extraction")
            } else {
                expect(false, "expected extractionFailed, got \(err)")
            }
        }
        let extractedFilesAfterSizeReject = (try? FileManager.default.contentsOfDirectory(atPath: stageSize.path)) ?? []
        expect(extractedFilesAfterSizeReject.isEmpty, "staging dir remains empty when pre-extraction byte cap triggers")

        let tightEntryVerifier = LiveUpdateVerifier(maxExtractedBytes: 10 * 1024 * 1024, maxArchiveEntries: 1)
        let stageEntries = try UpdateSecurity.createPrivateTempDirectory(prefix: "test-stage-entrycap")
        defer { try? FileManager.default.removeItem(at: stageEntries) }
        do {
            _ = try await tightEntryVerifier.extractAndInspectBundle(
                zipURL: bombZip,
                expectedVersion: SemVer(1, 4, 0),
                stagingRoot: stageEntries
            )
            expect(false, "zip exceeding maxArchiveEntries should throw")
        } catch let err as AutoUpdaterError {
            if case .extractionFailed(let detail) = err {
                expect(detail.contains("too many entries"), "rejects excessive-entry zip before extraction")
            } else {
                expect(false, "expected extractionFailed, got \(err)")
            }
        }
    } catch {
        expect(false, "zip bomb guard test setup failed: \(error)")
    }
}

@MainActor
private func testHTTP403RateLimitAndURLProtocolTransport(workspace: TempWorkspace) async {
    print("8. HTTP 403 vs rate-limit classification and URLProtocol transport tests")

    let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)

    // 8a. Plain HTTP 403 (X-RateLimit-Remaining != 0, no Retry-After, no rate-limit body) -> httpError(403)
    let plain403 = URLSessionUpdateTransport.classifyErrorResponse(
        statusCode: 403,
        headers: ["X-RateLimit-Remaining": "59"],
        body: Data("{\"message\":\"Forbidden\"}".utf8),
        now: fixedNow
    )
    if case .httpError(let code, _) = plain403 {
        expect(code == 403, "plain HTTP 403 is classified as httpError(403), not rate limit")
    } else {
        expect(false, "expected httpError(403), got \(plain403)")
    }

    // 8b. HTTP 403 with X-RateLimit-Remaining: 0 and X-RateLimit-Reset -> rateLimited with exact delta
    let resetEpoch = Int(fixedNow.timeIntervalSince1970) + 420
    let primaryRateLimit403 = URLSessionUpdateTransport.classifyErrorResponse(
        statusCode: 403,
        headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "\(resetEpoch)"],
        body: Data(),
        now: fixedNow
    )
    if case .rateLimited(let code, let retryAfter, _) = primaryRateLimit403 {
        expect(code == 403 && retryAfter == 420, "403 with X-RateLimit-Remaining: 0 parses X-RateLimit-Reset delta (420s)")
    } else {
        expect(false, "expected rateLimited for 403 remaining=0, got \(primaryRateLimit403)")
    }

    // 8c. HTTP 403 with secondary rate-limit body + Retry-After seconds -> rateLimited
    let secondary403 = URLSessionUpdateTransport.classifyErrorResponse(
        statusCode: 403,
        headers: ["Retry-After": "180"],
        body: Data("{\"message\":\"You have exceeded a secondary rate limit\"}".utf8),
        now: fixedNow
    )
    if case .rateLimited(let code, let retryAfter, _) = secondary403 {
        expect(code == 403 && retryAfter == 180, "403 with Retry-After parses 180s delay")
    } else {
        expect(false, "expected rateLimited for secondary 403, got \(secondary403)")
    }

    // 8d. HTTP 429 with HTTP-date Retry-After -> rateLimited
    let httpDateFormatter = DateFormatter()
    httpDateFormatter.locale = Locale(identifier: "en_US_POSIX")
    httpDateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
    httpDateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    let futureDateStr = httpDateFormatter.string(from: fixedNow.addingTimeInterval(240))
    let limit429 = URLSessionUpdateTransport.classifyErrorResponse(
        statusCode: 429,
        headers: ["Retry-After": futureDateStr],
        body: Data(),
        now: fixedNow
    )
    if case .rateLimited(let code, let retryAfter, _) = limit429 {
        expect(code == 429 && retryAfter == 240, "429 parses HTTP-date Retry-After (240s)")
    } else {
        expect(false, "expected rateLimited for 429 HTTP-date, got \(limit429)")
    }

    // 8e. Live URLSessionUpdateTransport wired with MockURLProtocol: 403 forbidden vs 403 rate-limited vs 404 vs streaming download
    let mockTransport = URLSessionUpdateTransport(
        maxDownloadBytes: 64,
        configureSession: { config in
            config.protocolClasses = [MockURLProtocol.self]
        }
    )
    defer { MockURLProtocol.setHandler(nil) }

    MockURLProtocol.setHandler { req in
        let resp = HTTPURLResponse(
            url: req.url!,
            statusCode: 403,
            httpVersion: "HTTP/1.1",
            headerFields: ["X-RateLimit-Remaining": "42"]
        )!
        return (resp, Data("{\"message\":\"Forbidden\"}".utf8))
    }
    do {
        _ = try await mockTransport.fetchLatestRelease(userAgentVersion: "1.4.0")
        expect(false, "mock 403 should throw")
    } catch let err as AutoUpdaterError {
        if case .httpError(let code, _) = err {
            expect(code == 403, "URLSessionUpdateTransport surfaces plain 403 as httpError(403)")
        } else {
            expect(false, "expected httpError(403), got \(err)")
        }
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    MockURLProtocol.setHandler { req in
        let resp = HTTPURLResponse(
            url: req.url!,
            statusCode: 403,
            httpVersion: "HTTP/1.1",
            headerFields: ["X-RateLimit-Remaining": "0", "Retry-After": "90"]
        )!
        return (resp, Data())
    }
    do {
        _ = try await mockTransport.fetchLatestRelease(userAgentVersion: "1.4.0")
        expect(false, "mock rate-limited 403 should throw")
    } catch let err as AutoUpdaterError {
        if case .rateLimited(let code, let retryAfter, _) = err {
            expect(code == 403 && retryAfter == 90, "URLSessionUpdateTransport surfaces rate-limited 403 with Retry-After")
        } else {
            expect(false, "expected rateLimited, got \(err)")
        }
    } catch {
        expect(false, "unexpected error: \(error)")
    }

    // Streaming download: valid SHA-256 passes, oversize payload blocked by maxDownloadBytes
    let payload = Data("small-valid-zip-bytes".utf8)
    let expectedHex = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    MockURLProtocol.setHandler { req in
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (resp, payload)
    }
    do {
        let dlDir = workspace.root.appendingPathComponent("MockDL", isDirectory: true)
        try FileManager.default.createDirectory(at: dlDir, withIntermediateDirectories: true)
        let saved = try await mockTransport.downloadAsset(
            from: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip")!,
            expectedSHA256: expectedHex,
            userAgentVersion: "1.4.0",
            destinationDirectory: dlDir
        )
        expect((try? Data(contentsOf: saved)) == payload, "StreamingDownloadSessionDelegate writes verified payload outside lock")
    } catch {
        expect(false, "valid streaming download failed: \(error)")
    }

    let hugePayload = Data(repeating: 0x41, count: 128) // > maxDownloadBytes (64)
    MockURLProtocol.setHandler { req in
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (resp, hugePayload)
    }
    do {
        let dlDir2 = workspace.root.appendingPathComponent("MockDLHuge", isDirectory: true)
        try FileManager.default.createDirectory(at: dlDir2, withIntermediateDirectories: true)
        _ = try await mockTransport.downloadAsset(
            from: URL(string: "https://github.com/cortexuvula/hermes-usage-menubar/releases/download/v1.4.0/HermesUsage-notarized-stapled.zip")!,
            expectedSHA256: nil,
            userAgentVersion: "1.4.0",
            destinationDirectory: dlDir2
        )
        expect(false, "oversized download should fail")
    } catch let err as AutoUpdaterError {
        expect(err == .downloadTooLarge(maxBytes: 64), "StreamingDownloadSessionDelegate enforces maxDownloadBytes cap")
    } catch {
        expect(false, "unexpected error on oversized download: \(error)")
    }
}

@MainActor
private func testSubprocessRunnerHardening() async {
    print("9. SubprocessRunner cancellation, timeout/grandchild FD guard, and UTF-8 truncation")

    // 9a. Swift Task cancellation promptly terminates child process and throws CancellationError
    do {
        let start = Date()
        let task = Task {
            try await SubprocessRunner.run(
                executablePath: "/bin/sleep",
                arguments: ["30"],
                timeout: 30
            )
        }
        // Give spawn a tiny moment to start, then cancel
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        do {
            _ = try await task.value
            expect(false, "cancelled SubprocessRunner task should throw CancellationError")
        } catch is CancellationError {
            let elapsed = Date().timeIntervalSince(start)
            expect(elapsed < 3.0, "cancelled SubprocessRunner terminated promptly (\(String(format: "%.2fs", elapsed)))")
        } catch {
            expect(false, "expected CancellationError, got \(error)")
        }
    }

    // 9b. Timed-out child spawning a grandchild holding stdout open does NOT hang group.wait()
    do {
        let start = Date()
        let result = try await SubprocessRunner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", "(/bin/sleep 30) & /bin/sleep 30"],
            timeout: 0.25
        )
        let elapsed = Date().timeIntervalSince(start)
        expect(result.timedOut, "SubprocessRunner marks timed-out process as timedOut")
        expect(elapsed < 3.0, "SubprocessRunner does not hang on grandchild stdout FD (\(String(format: "%.2fs", elapsed)))")
    } catch {
        expect(false, "timeout/grandchild test threw unexpectedly: \(error)")
    }

    // 9c. Truncating multi-byte UTF-8 at cap boundary preserves prefix instead of wiping buffer to ""
    do {
        // Each '😀' is 4 UTF-8 bytes; cap=10 splits the 3rd emoji mid-sequence (bytes 8..9)
        let result = try await SubprocessRunner.run(
            executablePath: "/usr/bin/printf",
            arguments: ["%s", "😀😀😀😀"],
            timeout: 10,
            maxCapturedBytes: 10
        )
        expect(result.terminationStatus == 0, "printf exited 0")
        expect(result.stdout.hasPrefix("😀😀") && !result.stdout.isEmpty,
               "UTF-8 boundary truncation preserves valid prefix via String(decoding:as:UTF8.self) (got \(result.stdout.debugDescription))")
    } catch {
        expect(false, "UTF-8 truncation test failed: \(error)")
    }
}

// MARK: - Entry Point

@main
struct AutoUpdaterTestsMain {
    static func main() async {
        let workspace: TempWorkspace
        do {
            workspace = try TempWorkspace()
        } catch {
            print("FAIL: could not create temp workspace: \(error)")
            exit(1)
        }
        defer { workspace.cleanup() }

        await runAll(workspace: workspace)

        let totalPasses = passes
        let totalFailures = failures
        print("")
        print("\(totalPasses) passed, \(totalFailures) failed")
        exit(totalFailures == 0 ? 0 : 1)
    }

    @MainActor
    private static func runAll(workspace: TempWorkspace) async {
        testSemVer()
        await testGitHubParsingAndSecurity(workspace: workspace)
        await testDailyThrottleAndScheduling()
        await testDismissSkipAndOpenReleasePage()
        await testInstallPipelineAndCleanup(workspace: workspace)
        testInstallerPreflightAndHelperArgs(workspace: workspace)
        await testLiveUpdateVerifierWithRealZips(workspace: workspace)
        await testHTTP403RateLimitAndURLProtocolTransport(workspace: workspace)
        await testSubprocessRunnerHardening()
    }
}
