# Hermes Usage — macOS menu bar app

A native macOS port of [r0b0tlab/omarchy-hermes-usage](https://github.com/r0b0tlab/omarchy-hermes-usage).
The original is an Omarchy (Linux/Quickshell) plugin that shows Hermes Agent usage
in the desktop agents panel. This port keeps the exact same collector (pure Python
stdlib, reads Hermes's local SQLite `state.db`) and replaces the Quickshell QML
panel with a SwiftUI menu bar app.

## What it shows

- Menu bar: today's total tokens next to a gauge icon
- Popover: today's tokens/prompts/sessions, 7-day token bars, per-model breakdown,
  all-time tokens/calls/estimated cost, per-provider tokens + cost
- Real-time local `FSEvents` file watching on `~/.hermes` (1–2 s debounced updates
  on `state.db` / WAL / `profiles/` changes; ~0.5 s `--limits-only` quota sync on
  `usage-export/` updates), 30 s popover-open freshness check, 15-minute fallback
  poll, and manual Refresh button — 100% local SQLite & JSON only
- Local delta-checkpointing (`~/Library/Application Support/ca.andrehugo.hermes-usage/delta-checkpoints.sqlite3`)
  for accurate per-day attribution of multi-day sessions without modifying Hermes Agent
- Accounts/quota section: per-provider quota windows or USD credit, reset time,
  and freshness — or an honest empty state when no snapshot is available
- Built-in updater for signed GitHub releases (daily check on release builds;
  downloads and installs only on explicit user action)

## Privacy & Updates

- **Usage monitoring is 100% local (zero network, zero credentials):** The vendored
  Python collector reads only local Hermes SQLite stores (`~/.hermes/state.db` and
  `~/.hermes/profiles/*/state.db`) and any local `hermes-usage-export` quota snapshots,
  and the app watches those local files via macOS `FSEvents`. For accurate daily
  attribution across multi-day sessions, full local runs also maintain a strictly
  local, private delta-checkpoint SQLite database at
  `~/Library/Application Support/ca.andrehugo.hermes-usage/delta-checkpoints.sqlite3`
  storing only aggregate token/call/cost counters and timestamps (no prompts,
  messages, or credentials). Usage collection, live file watching, `--limits-only`
  quota sync, and the manual Refresh button make **no network calls** and require
  **no credentials**.
- **Automatic update checks (release builds only):** Signed release builds
  (`HermesUsageReleaseChannel=release` with a non-`0.0.0` SemVer) automatically
  send an unauthenticated HTTPS `GET` to
  `https://api.github.com/repos/cortexuvula/hermes-usage-menubar/releases/latest`
  at most once every 24 hours (with exponential / `Retry-After` backoff on errors
  or rate limits), sending only `User-Agent: HermesUsage/<version>`. No usage data,
  identifiers, or telemetry are ever sent.
- **Dev/local builds do not auto-check:** Untagged (`0.0.0`) and non-release-channel
  builds skip automatic background checks; manual **Check for Updates…** still works
  when invoked from the More menu or About window.
- **Verified in-place installation:** Release archives are downloaded only when you
  click **Install Update**, restricted to trusted GitHub HTTPS hosts, checked
  against SHA-256 (when provided), guarded against oversized/excessive zip archives,
  and verified with strict deep `codesign`, macOS Gatekeeper (`spctl`), Developer ID
  Application authority, and fail-closed Team ID pinning before an atomic in-place swap.

## Panel appearance and contrast

The popover uses opaque, appearance-specific backgrounds: light `#F2F2F2`
(`[242,242,242]`), dark `#1E1E1E` (`[30,30,30]`). The previous translucent
material made every contrast ratio depend on the desktop behind the panel;
on a real composite (a dark panel over a bright desktop) no dark or mid text
at any reachable hue could hit 4.5:1. Opaque backgrounds are what make stable
contrast guarantees possible — composited measurements land exactly on the
authored sRGB values.

### Text palette

Neutral text colours, measured on their own opaque backgrounds:

| Tier | Light | Contrast | Dark | Contrast |
|---|---|---|---|---|
| Primary | `#1D1D1F` | 15.034:1 | `#FFFFFF` | 16.671:1 |
| Secondary | `#5A5A60` | 6.118:1 | `#C7C7CC` | 9.899:1 |
| Tertiary | `#6E6E73` | 4.530:1 | `#B0B0B8` | 7.739:1 |

Accents are per-appearance and graphic-only — never used as text colour:

| Purpose | Light | Contrast | Dark | Contrast |
|---|---|---|---|---|
| Warning / caution | `#B25E00` | 4.174:1 (3:1 non-text ✓) | `#FF9F0A` | 8.110:1 |
| Success / healthy | `#0A6B2E` | 5.945:1 | `#30D158` | 8.246:1 |

Status colour is carried on supplementary glyphs that are hidden from
VoiceOver (accessibility-element set to `false`). The status is announced
once, from the words. Colour is supplementary; the words are the message.

### Footer and warning wording

The bare em dash that previously stood alone in the footer was replaced with
"Not updated". The dash's 1 px stroke reached only ~70% of its authored
colour at 1×, rendering 3.1964:1 where the authored value is 6.118:1. The
⚠️ emoji previously embedded in the call-coverage warning text was removed,
leaving a single decorative, AX-hidden glyph as the only warning marker.

### Text size

The menu-bar popover renders at fixed type sizes and does not follow the macOS
preferred reading size (macOS exposes no public API for menu bar popovers to read
or observe preferred reading size; Apple's `dynamicTypeSize` documentation notes
that it does not affect text size on macOS). The standalone **About Hermes Usage**
window is a standard resizable `Window` scene that auto-sizes with its content.

## Contrast verification notes

Screen-composited contrast checks across Light (`#F2F2F2`) and Dark (`#1E1E1E`)
appearances confirmed a minimum text contrast ratio of **4.535:1** across tested
popover states (overview, totals, models, providers, workloads, feedback, fallback,
no-stores, stale, and populated quota states), with footer ink at 6.118:1 light /
9.899:1 dark across bright, mid, and dark desktop backdrops.

**Scope limitations:** no VoiceOver speech traversal was performed (AX hierarchy
was enumerated programmatically); this is not whole-app WCAG conformance; native
tooltip visuals were not measured.

## Accounts / quota section

The accounts/quota section shows per-provider quota windows or USD credit
with reset time and freshness. When no quota snapshot is available, the
section renders an honest empty state. The empty state means *no quota
snapshot is available* — not that the plugin is uninstalled, and not that
access was denied. A "denied" status appears only as an explicit exported
status from the companion plugin.

Observations carry a 600 s TTL. Local `FSEvents` watching on `~/.hermes/usage-export/`
triggers a fast `--limits-only` quota sync (~0.5 s debounce, skipping SQLite store
scans) whenever a companion exporter updates snapshot files, and crossing an
`expiresAt` or `resetAt` boundary automatically triggers both UI invalidation and
a local `--limits-only` re-read (subject to cooldown). The ordinary Refresh button
rereads local files only and never initiates network requests or credential access.

Notable quota-display behaviours:

1. **Nil `resetAt`** renders "Reset time unavailable" on its own line instead of a
   bare em dash. The collector retains `reset is None` windows as valid data, so
   nil stays distinct from "no reset scheduled".
2. **Window crossing:** When a quota window crosses its `resetAt` while the panel
   is open, the UI renders "reset passed — awaiting re-observation" and omits the
   stale percentage from both the visible row and its accessibility announcement.

## Build

From any clone location, pass an explicit install directory:

```bash
HERMES_USAGE_INSTALL_DIR="$PWD/dist" ./build.sh
```

Or build and install into a temporary directory without touching `~/Applications`:

```bash
HERMES_USAGE_BUILD_DIR=/tmp/hermes-build HERMES_USAGE_INSTALL_DIR=/tmp/hermes-apps ./build.sh
```

Requires Xcode command-line tools (`swiftc`) and Python 3 with Pillow (for icon
generation). The repository includes its own vendored collector
(`collector/hermes-usage.py` and `hermes-usage-export/quota_io.py`), so local
builds, CI, and releases package the exact same collector with no external
checkout required. The current target is **arm64 (Apple Silicon) only**.

Usage:

```bash
./build.sh [SHORT_VERSION [BUILD_VERSION]]
```

Positional arguments take precedence over `HERMES_USAGE_SHORT_VERSION` and
`HERMES_USAGE_BUILD_VERSION`. `SHORT_VERSION` must be strict `MAJOR.MINOR.PATCH`
with no leading zeros (e.g., `1.4.2`).

Configuration (environment variables):

| Variable | Default | Purpose |
|---|---|---|
| `HERMES_USAGE_INSTALL_DIR` | `~/Applications` | Install destination (required when building outside the canonical checkout unless `HERMES_USAGE_ALLOW_LIVE_INSTALL=1`) |
| `HERMES_USAGE_BUILD_DIR` | `<src>/build` | Build output directory (redirect for CI/testing) |
| `HERMES_USAGE_SHORT_VERSION` | `0.0.0` | Stamped `CFBundleShortVersionString` (overridden by positional arg 1) |
| `HERMES_USAGE_BUILD_VERSION` | `GITHUB_RUN_NUMBER` or git commit count | Stamped `CFBundleVersion` (overridden by positional arg 2) |
| `HERMES_USAGE_RELEASE_CHANNEL` | *(empty)* | Set to `release` to stamp `HermesUsageReleaseChannel=release` (requires non-`0.0.0` version) |
| `HERMES_USAGE_EXPECTED_TEAM_ID` | *(empty)* | Optional 10-char Apple Team ID stamped into `HermesUsageExpectedTeamID` for fail-closed updater pinning |
| `HERMES_USAGE_ALLOW_LIVE_INSTALL` | `0` | Set to `1` to explicitly allow installing into `~/Applications/HermesUsage.app` from a non-canonical checkout |
| `COLLECTOR_SRC` | `<src>` (repo-owned collector) | Optional compatibility override for an external `omarchy-hermes-usage` checkout |
| `HERMES_USAGE_SRC` | script's directory | Source root (rarely needed) |
| `PYTHON` | `python3` | Python interpreter with Pillow used for `make_icon.py` |

**Live-app safety guard:** Installing or building directly into
`~/Applications/HermesUsage.app` without redirecting `HERMES_USAGE_INSTALL_DIR`
is only permitted when both the script directory and `HERMES_USAGE_SRC` resolve to
the canonical checkout (`~/Development/hermes-usage-menubar`), unless you explicitly
opt in with `HERMES_USAGE_ALLOW_LIVE_INSTALL=1`. From any other clone location,
`build.sh` refuses to overwrite the live app unless you redirect
`HERMES_USAGE_INSTALL_DIR` (and `HERMES_USAGE_BUILD_DIR` if redirected there) or set
`HERMES_USAGE_ALLOW_LIVE_INSTALL=1`.

All inputs (including Pillow availability and destination path checks) are validated
before building in a private staging directory; existing bundles are only replaced
after compilation, codesigning, plist linting, and strict signature verification
succeed.

## Start at login

Automatic launch at login is **opt-in** — `build.sh` does not create a LaunchAgent.
To start the app automatically at login, copy the built `HermesUsage.app` to
`~/Applications/HermesUsage.app` and create
`~/Library/LaunchAgents/ca.andrehugo.hermes-usage.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>ca.andrehugo.hermes-usage</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-a</string>
        <string>/Users/YOU/Applications/HermesUsage.app</string>
    </array>
    <key>RunAtLoad</key><true/>
</dict>
</plist>
```

Load it with:

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/ca.andrehugo.hermes-usage.plist
```

If you previously installed that LaunchAgent and want to remove it:

```bash
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/ca.andrehugo.hermes-usage.plist
rm ~/Library/LaunchAgents/ca.andrehugo.hermes-usage.plist
```

## Notes / differences from the Omarchy original

- The collector (`collector/hermes-usage.py`) and quota schema helper
  (`hermes-usage-export/quota_io.py`) are vendored from
  [r0b0tlab/omarchy-hermes-usage](https://github.com/r0b0tlab/omarchy-hermes-usage)
  and maintained in-repo with local accuracy and hardening fixes (unified
  canonical provider keys, bounded read-only transactions, lifetime-scoped daily
  attribution, consistent accounting date, aggregate overflow protection, and
  optional `--checkpoint-db` local delta-checkpointing). The Linux-only pidfd
  supervision (`launch.py`/`bootstrap.py`) is not needed — the app runs the
  collector directly via `/usr/bin/python3 -I -B ... --force --checkpoint-db <path>`
  on full refreshes (and `--limits-only` without `--checkpoint-db` for fast
  quota-only syncs), driven by real-time local `FSEvents` watching with a
  15-minute fallback timer.
- Quota export (`hermes-usage-export`) is a separate, optional Hermes plugin
  (`hermes plugins install <repo>#hermes-usage-export`); the collector includes
  any exported `accounts` observations in its JSON. The app now renders
  per-provider quota windows or USD credit when a snapshot is available; see
  "Accounts / quota section" above.
- Numbers shown are "device" scope: they sum across all profiles' stores on this
  machine (matching the upstream collector's semantics), not per-profile.
  **For diagnostics:** the collector's `scope` field is an *intent* label, not a
  measurement of which store was read — a run under
  `HERMES_HOME=~/.hermes/profiles/<name>` reports `scope: device` over that
  profile's own figures (illustrated in a single minute: ~2.1M profile-scoped
  against ~8.2M device-wide, both labelled `scope: device`). Print the effective
  `HERMES_HOME` alongside any number you quote, and treat a quoted count as a
  timestamped observation rather than a value to compare against — the totals grow
  as work happens. The app itself launches from LaunchAgent context with no
  override, so the figures it shows are device-wide.
- Daily attribution uses exact local delta checkpoints recorded in
  `~/Library/Application Support/ca.andrehugo.hermes-usage/delta-checkpoints.sqlite3`
  while the app is running, falling back to assistant-message activity or span
  estimates for offline or pre-checkpoint gaps (and surfaced transparently in the
  popover Today/7d section).

MIT — see LICENSE (upstream) and HermesUsage.swift.

## Known app behaviour: a failed copy empties the clipboard

`Copy usage summary` is the only clipboard writer. Its path calls
`NSPasteboard.clearContents()` before writing the receipt, so if the write is
then **rejected** — a pasteboard-server failure, not a no-data or formatting
case, since the receipt is built before the clipboard is touched — the clipboard
is left empty rather than retaining what it held.

Restoring the previous contents would require the app to **read** your clipboard
first. This app otherwise never reads it, and that guarantee is worth more than
covering a rare failure, so the behaviour is documented here rather than fixed.
Reordering the code does not help: the receipt is already constructed before the
clipboard is touched, and the clear/write pair is atomic from the app's side.

## Collector SQLite read-only behavior

The vendored collector (`collector/hermes-usage.py` `connect()`) opens stores
strictly without creating files: it attempts SQLite URI `mode=ro` first, and if
a WAL setup rejects `mode=ro`, falls back only to URI `mode=rw` (which refuses
missing files instead of creating empty ones) with immediate `PRAGMA query_only = ON`.

## Collector known limits

The collector reads each store under a fixed budget of 5,000,000 SQLite VM
operations. A store that exceeds it is marked truncated and its local statistics
are omitted; quota sections are not affected.

For today's session and prompt counts the collector prefers a timestamp index
over a plain table scan: it seeks only the spellings that can fall on today's
date, which is what keeps large stores affordable. The seek path costs about
6,000 operations before its first row and then 15 to 18.5 per row dated today; a
plain scan costs 4 per row. That trade leaves stores that complete on the scan
but not on the seek path. They are documented here rather than fixed. Each was
measured on SQLite 3.51.0 with a synthetic store built to the edge of the budget;
a smaller store of the same shape completes on both paths, and the two paths
always return the same counts.

- The plain scan itself fits about 800,000 rows (4.4M operations). The all-time
  prompt count alone fits about 3.3 million.
- Rows whose timestamp starts with a sign, a space or a zero are all visited, as
  are exponent spellings whose mantissa is a date-like prefix with another
  exponent (`1781593e5`) and 11-digit values that sort like today's date but read
  as milliseconds: 800,000 such rows cost 6.0M operations.
- Every BLOB key falls in the seek path's last range and is visited: 800,000
  numeric BLOB timestamps take the seek path to 5.2M operations, where the scan
  needs 4.4M.
- From about 40% of a store's rows dated today the seek path is the dearer one,
  and from about 240,000 of 400,000 rows it exceeds the budget (5.04M against
  4.00M for the scan).
- Without a usable timestamp index, or in a database whose encoding is not UTF-8,
  the collector always takes the plain scan.
