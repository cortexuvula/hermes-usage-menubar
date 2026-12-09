// t_c9ec490a + #14: About-panel version identity tests. Compiled with the
// library portion of the app (HermesUsage.swift, WITHOUT the @main file).
// Drives AppVersion's four paths — published release (explicit channel),
// versioned non-release build, untagged/dev, and plist-read failure — with
// exact rendered strings asserted.
import Foundation

var failures = 0
var passes = 0

func expect(_ cond: Bool, _ label: String) {
    if cond { passes += 1; print("  ✓ \(label)") }
    else { failures += 1; print("  ✗ FAIL: \(label)") }
}

@main
struct AboutVersionTests {
    static func main() {
        print("About version identity: published release path (explicit release channel)")
        do {
            let release = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "77",
                "HermesUsageReleaseChannel": "release",
            ])
            expect(release.description == "1.2.3 (build 77)",
                   "release description is exactly '1.2.3 (build 77)'")
            expect(release.isAvailable, "release identity is available")
            expect(!release.isDevBuild, "release is not a dev build")
            expect(release.isPublishedRelease, "explicit release channel marks published release")
            expect(release.shortVersionDisplay == "1.2.3",
                   "release panel Version field is exactly '1.2.3'")
            expect(release.buildDisplay == "77",
                   "release panel Build field is exactly '77'")
            expect(release.statusDisplay == "Release",
                   "release panel Status field is exactly 'Release'")
        }

        print("About version identity: versioned non-release build path (#14)")
        do {
            // Nonzero marketing version WITHOUT explicit release-channel metadata
            // (local builds, manual workflow_dispatch probes) must say "Versioned build",
            // never claim to be a published "Release".
            let localVersioned = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "77",
            ])
            expect(localVersioned.description == "1.2.3 (build 77)",
                   "versioned build description is '1.2.3 (build 77)'")
            expect(localVersioned.isAvailable, "versioned build identity is available")
            expect(!localVersioned.isDevBuild, "versioned build is not 0.0.0 dev")
            expect(!localVersioned.isPublishedRelease, "absent release channel is not a published release")
            expect(localVersioned.statusDisplay == "Versioned build",
                   "absent release channel renders 'Versioned build', got '\(localVersioned.statusDisplay)'")

            let unknownChannel = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "77",
                "HermesUsageReleaseChannel": "probe",
            ])
            expect(!unknownChannel.isPublishedRelease, "non-release channel is not a published release")
            expect(unknownChannel.statusDisplay == "Versioned build",
                   "non-release channel renders 'Versioned build', got '\(unknownChannel.statusDisplay)'")
        }

        print("About version identity: untagged/dev path")
        do {
            let dev = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "0.0.0",
                "CFBundleVersion": "412",
            ])
            expect(dev.description == "0.0.0 (build 412)",
                   "dev description is exactly '0.0.0 (build 412)'")
            expect(dev.isAvailable, "dev identity is available")
            expect(dev.isDevBuild, "0.0.0 stamp marks the build as dev")
            expect(!dev.isPublishedRelease, "0.0.0 is never a published release")
            expect(dev.shortVersionDisplay == "0.0.0",
                   "dev panel Version field is exactly '0.0.0' (not a release number)")
            expect(dev.buildDisplay == "412",
                   "dev panel Build field is the derived build number '412'")
            expect(dev.statusDisplay == "Development build (untagged)",
                   "dev panel Status field says 'Development build (untagged)'")

            // Even if someone erroneously attached release channel to 0.0.0, dev still wins.
            let devWithChannel = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "0.0.0",
                "CFBundleVersion": "412",
                "HermesUsageReleaseChannel": "release",
            ])
            expect(!devWithChannel.isPublishedRelease, "0.0.0 with release channel still not a published release")
            expect(devWithChannel.statusDisplay == "Development build (untagged)",
                   "0.0.0 always reports Development build (untagged)")
        }

        print("About version identity: plist-read failure path")
        do {
            let missing = AppVersion(infoDictionary: nil)
            expect(missing.description == "version unavailable",
                   "nil plist description is exactly 'version unavailable'")
            expect(!missing.isAvailable, "nil plist identity is unavailable")
            expect(!missing.isDevBuild, "nil plist never claims dev status")
            expect(!missing.isPublishedRelease, "nil plist never claims published release")
            expect(missing.shortVersionDisplay == "version unavailable",
                   "nil plist panel Version field is 'version unavailable' (not empty)")
            expect(missing.buildDisplay == "version unavailable",
                   "nil plist panel Build field is 'version unavailable' (not empty)")
            expect(missing.statusDisplay == "version unavailable",
                   "nil plist panel Status field is 'version unavailable' (not empty)")
        }

        print("About version identity: guard-parity edges (t_b2280a32)")
        do {
            let noKeys = AppVersion(infoDictionary: [
                "CFBundleName": "Hermes Usage",
                "CFBundleIdentifier": "ca.andrehugo.hermes-usage",
            ])
            expect(noKeys.description == "version unavailable",
                   "plist without version keys renders 'version unavailable'")

            let empty = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "",
                "CFBundleVersion": "",
            ])
            expect(empty.description == "version unavailable",
                   "empty string values render 'version unavailable'")
            expect(empty.shortVersionDisplay == "version unavailable",
                   "empty Version field renders 'version unavailable' (never empty string)")

            let noBuild = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": "1.2.3",
                "HermesUsageReleaseChannel": "release",
            ])
            expect(noBuild.description == "version unavailable",
                   "short version without build renders 'version unavailable'")
            expect(!noBuild.isPublishedRelease, "partial identity is not a published release")

            let noShort = AppVersion(infoDictionary: [
                "CFBundleVersion": "77",
            ])
            expect(noShort.description == "version unavailable",
                   "build without short version renders 'version unavailable'")
            expect(!noShort.isAvailable, "partial identity is unavailable")

            let wrongType = AppVersion(infoDictionary: [
                "CFBundleShortVersionString": 1,
                "CFBundleVersion": 2,
            ])
            expect(wrongType.description == "version unavailable",
                   "non-string plist values render 'version unavailable'")
        }

        print("")
        print("\(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
