import SwiftUI
import AppKit

// MARK: - App

@main
struct HermesUsageApp: App {
    @StateObject private var model = UsageModel()
    @StateObject private var updater = AutoUpdater(
        currentVersionString: AppVersion.current.shortVersion ?? "",
        isReleaseChannel: AppVersion.current.isPublishedRelease
    )

    var body: some Scene {
        MenuBarExtra {
            ContentView()
                .environmentObject(model)
                .environmentObject(updater)
                .onAppear {
                    model.startIfNeeded()
                    model.refreshIfStale()
                    updater.start()
                    updater.checkIfDue()
                }
        } label: {
            MenuBarLabelView(model: model, updater: updater)
        }
        .menuBarExtraStyle(.window)

        // t_c9ec490a: standard About window, opened from the popover
        // footer's More menu. A real Window scene — not a popover section —
        // so it does not inherit ContentView's fixed 340 pt popover width,
        // auto-sizes with the content at large accessibility text sizes,
        // and is user-resizable (.contentMinSize).
        Window("About Hermes Usage", id: "about") {
            AboutPanel(version: .current, updater: updater)
        }
        .windowResizability(.contentMinSize)
    }
}

// MARK: - t_c9ec490a: About panel

/// Standard About panel: app name, one-line description, version, build,
/// and development status. Every version value comes from `AppVersion` —
/// the single bundle-plist reader the copied receipt uses — so the panel
/// adds no data path of its own. AX contract: each value is its own
/// `Text` (a real AXStaticText per value, never a merged blob or a drawn
/// glyph); the icon is decorative and AX-hidden. No fixed height and only
/// a minimum width, so the window grows with the content at large system
/// text sizes instead of clipping.
struct AboutPanel: View {
    let version: AppVersion
    @ObservedObject var updater: AutoUpdater

    var body: some View {
        let updateInfo = aboutUpdatePresentation(
            state: updater.state,
            currentVersionDisplay: updater.currentVersion?.tagString ?? version.shortVersionDisplay,
            isAutomaticCheckEnabled: updater.isAutomaticCheckEnabled,
            skippedVersion: updater.skippedVersion
        )
        VStack(spacing: 16) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("Hermes Usage")
                    .font(.title2.weight(.semibold))
                Text("Menu-bar summary of local Hermes Agent usage on this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300)
            }

            VStack(spacing: 0) {
                aboutRow(label: "Version", value: version.shortVersionDisplay)
                Divider()
                    .padding(.horizontal, 12)
                aboutRow(label: "Build", value: version.buildDisplay)
                Divider()
                    .padding(.horizontal, 12)
                aboutRow(label: "Status", value: version.statusDisplay)
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            .frame(maxWidth: 300)

            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    if updater.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(updateInfo.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    if updateInfo.isInstallAction {
                        Button(updateInfo.actionTitle) {
                            updater.installAvailableUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(updateInfo.isActionDisabled)
                    } else {
                        Button(updateInfo.actionTitle) {
                            updater.checkNow(userInitiated: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(updateInfo.isActionDisabled)
                    }

                    if updateInfo.showOpenReleasePage {
                        Button(updater.availableRelease != nil ? "Release Notes" : "Open Release Page") {
                            updater.openReleasePage(updater.availableRelease)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .frame(maxWidth: 300)
        }
        .padding(24)
        .frame(minWidth: 300)
        .onAppear {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    /// One label Text + one value Text per row — two distinct AXStaticTexts,
    /// so screen readers announce each field separately.
    private func aboutRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: 24)
            Text(value)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Menu bar label view

struct MenuBarLabelView: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var updater: AutoUpdater

    var body: some View {
        let presentation = menuBarPresentation(
            model: model,
            availableUpdateVersion: menuBarAvailableUpdateVersion(
                state: updater.state,
                isUpdateBannerVisible: updater.isUpdateBannerVisible
            )
        )
        HStack(spacing: 4) {
            Image(systemName: presentation.symbolName)
                .accessibilityHidden(true)
            Text(presentation.statusText)
                .font(.system(.body, design: .rounded, weight: .medium))
                .monospacedDigit()
        }
        .help(presentation.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityLabel)
        .onAppear {
            // Start the daily updater as soon as the menu bar status item mounts,
            // since MenuBarExtra(.window) does not mount ContentView until clicked.
            updater.start()
        }
    }
}
