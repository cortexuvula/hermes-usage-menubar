#!/bin/bash
# Build Hermes Usage menu bar app for macOS
# Resolves all paths against the caller's working directory before any
# directory change, compares destinations by filesystem identity and volume
# case behavior, rejects symlink bundle entries, packages the repository-owned
# collector by default, validates all inputs and Pillow before altering output,
# builds + verifies in a private staging directory, and publishes into each
# destination via a verified sibling copy with rollback on failure.
set -euo pipefail

ORIG_PWD="$(pwd)"

fail() { echo "build.sh: $1" >&2; exit 1; }

# System Python is always present on macOS (Xcode CLT) and used only for
# filesystem-identity / case-aware path queries. Icon generation uses PYTHON_BIN.
PATH_PY="/usr/bin/python3"
if [ ! -x "$PATH_PY" ]; then
  PATH_PY="$(command -v python3 || true)"
fi
[ -n "$PATH_PY" ] || fail "python3 not found"

# Query filesystem-aware path operations via Python so APFS case-insensitivity,
# F_GETPATH canonical casing, symlinks, and (st_dev, st_ino) identity are handled
# accurately for both existing and not-yet-existing paths.
path_helper() {
  "$PATH_PY" -I -B - "$ORIG_PWD" "$@" <<'PY'
import fcntl, os, stat, sys

F_GETPATH = 50
PC_CASE_SENSITIVE = 11

orig_pwd = sys.argv[1]
cmd = sys.argv[2]

def anchor(raw: str) -> str:
    return raw if os.path.isabs(raw) else os.path.join(orig_pwd, raw)

def canonical_and_key(raw: str) -> tuple[str, str]:
    real = os.path.realpath(anchor(raw))
    probe = real
    tail: list[str] = []
    while not os.path.exists(probe):
        parent, base = os.path.split(probe)
        if parent == probe:
            break
        if base:
            tail.append(base)
        probe = parent
    canon_anc = probe
    case_sensitive = False
    if os.path.exists(probe):
        try:
            st = os.stat(probe)
        except OSError:
            st = None
        if st is not None:
            if tail and not stat.S_ISDIR(st.st_mode):
                sys.stderr.write(f"build.sh: invalid path '{raw}' — non-directory ancestor '{probe}'\n")
                sys.exit(1)
            open_flags = None
            if stat.S_ISDIR(st.st_mode):
                open_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NONBLOCK | os.O_CLOEXEC
            elif stat.S_ISREG(st.st_mode):
                open_flags = os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC
            if open_flags is not None:
                try:
                    fd = os.open(probe, open_flags)
                    try:
                        buf = fcntl.fcntl(fd, F_GETPATH, b"\x00" * 1024)
                        got = buf.split(b"\x00", 1)[0].decode("utf-8", "surrogateescape")
                        if got:
                            canon_anc = got
                    finally:
                        os.close(fd)
                except (OSError, ValueError):
                    pass
        try:
            case_sensitive = (os.pathconf(probe, PC_CASE_SENSITIVE) == 1)
        except OSError:
            case_sensitive = False
    full = os.path.join(canon_anc, *reversed(tail)) if tail else canon_anc
    full = os.path.normpath(full)
    key = full if case_sensitive else full.casefold()
    return full, key

def same_existing(a: str, b: str) -> bool:
    ra, rb = anchor(a), anchor(b)
    try:
        if os.path.exists(ra) and os.path.exists(rb):
            return os.path.samefile(ra, rb)
    except OSError:
        pass
    return False

def overlap(a: str, b: str) -> bool:
    if same_existing(a, b):
        return True
    _, ka = canonical_and_key(a)
    _, kb = canonical_and_key(b)
    if ka == kb:
        return True
    pa = ka.rstrip("/") + "/"
    pb = kb.rstrip("/") + "/"
    return ka.startswith(pb) or kb.startswith(pa)

if cmd == "abs":
    print(canonical_and_key(sys.argv[3])[0])
elif cmd == "same":
    a, b = sys.argv[3], sys.argv[4]
    _, ka = canonical_and_key(a)
    _, kb = canonical_and_key(b)
    sys.exit(0 if (same_existing(a, b) or ka == kb) else 1)
elif cmd == "overlap":
    sys.exit(0 if overlap(sys.argv[3], sys.argv[4]) else 1)
else:
    sys.exit(2)
PY
}

# Project root = canonical physical directory containing this script.
SCRIPT_DIR_RAW="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT_DIR="$(path_helper abs "$SCRIPT_DIR_RAW")"
SRC="$(path_helper abs "${HERMES_USAGE_SRC:-$SCRIPT_DIR}")"
# Repository-owned collector by default; COLLECTOR_SRC remains an explicit override.
COLLECTOR_SRC="$(path_helper abs "${COLLECTOR_SRC:-$SRC}")"
# Install destination — override to build without touching ~/Applications.
INSTALL_DIR="$(path_helper abs "${HERMES_USAGE_INSTALL_DIR:-$HOME/Applications}")"
# Build output directory — override to package outside the repo's build/ dir.
BUILD_DIR_OUT="$(path_helper abs "${HERMES_USAGE_BUILD_DIR:-$SRC/build}")"
# Python interpreter used for icon generation (override with PYTHON).
PYTHON_BIN="${PYTHON:-python3}"

APP="$BUILD_DIR_OUT/HermesUsage.app"
INSTALL_APP="$INSTALL_DIR/HermesUsage.app"

# ---- Version, release-channel, & Team ID stamping -----------------------
BUNDLE_SHORT_VERSION="${1:-${HERMES_USAGE_SHORT_VERSION:-}}"
BUNDLE_BUILD_VERSION="${2:-${HERMES_USAGE_BUILD_VERSION:-}}"
RELEASE_CHANNEL="${HERMES_USAGE_RELEASE_CHANNEL:-}"
EXPECTED_TEAM_ID="${HERMES_USAGE_EXPECTED_TEAM_ID:-}"

if [ -z "$BUNDLE_SHORT_VERSION" ]; then
  BUNDLE_SHORT_VERSION="0.0.0"
fi
if [ -z "$BUNDLE_BUILD_VERSION" ]; then
  if [ -n "${GITHUB_RUN_NUMBER:-}" ] && [[ "$GITHUB_RUN_NUMBER" =~ ^[0-9]+$ ]]; then
    BUNDLE_BUILD_VERSION="$GITHUB_RUN_NUMBER"
  else
    COMMIT_COUNT="$(git -C "$SRC" rev-list --count HEAD 2>/dev/null || true)"
    if [ -z "$COMMIT_COUNT" ]; then
      # Xcode-license wall: the Xcode-shim git can refuse to run (exit 69).
      COMMIT_COUNT="$(/Library/Developer/CommandLineTools/usr/bin/git -C "$SRC" rev-list --count HEAD 2>/dev/null || true)"
    fi
    BUNDLE_BUILD_VERSION="${COMMIT_COUNT:-0}"
  fi
fi

# Validate version, channel, and Team ID BEFORE any output or directory is touched.
SEMVER_COMPONENT='(0|[1-9][0-9]*)'
[[ "$BUNDLE_SHORT_VERSION" =~ ^${SEMVER_COMPONENT}\.${SEMVER_COMPONENT}\.${SEMVER_COMPONENT}$ ]] \
  || fail "invalid CFBundleShortVersionString '$BUNDLE_SHORT_VERSION' — required format is three period-separated non-negative integers without leading zeros (e.g. 1.2.3)"
[[ "$BUNDLE_BUILD_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] \
  || fail "invalid CFBundleVersion '$BUNDLE_BUILD_VERSION' — required format is one to three period-separated integers (digits and periods only)"
if [ -n "$RELEASE_CHANNEL" ]; then
  [ "$RELEASE_CHANNEL" = "release" ] \
    || fail "invalid HERMES_USAGE_RELEASE_CHANNEL '$RELEASE_CHANNEL' — only 'release' or empty is supported"
  [ "$BUNDLE_SHORT_VERSION" != "0.0.0" ] \
    || fail "invalid HERMES_USAGE_RELEASE_CHANNEL 'release' with untagged version 0.0.0"
fi
if [ -n "$EXPECTED_TEAM_ID" ]; then
  [[ "$EXPECTED_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] \
    || fail "invalid HERMES_USAGE_EXPECTED_TEAM_ID '$EXPECTED_TEAM_ID' — expected a 10-character uppercase alphanumeric Apple Team ID"
fi

# ---- Destination safety guards (filesystem identity + APFS case-aware) ---
CANONICAL_PATH="$HOME/Development/hermes-usage-menubar"
LIVE_APP_PATH="$HOME/Applications/HermesUsage.app"

# Reject symlinks at either final bundle entry so publication never unlinks
# a symlink alias while leaving its target stale (R2 #4).
if [ -L "$APP" ]; then
  fail "refusing to build over symlink bundle entry $APP"
fi
if [ -L "$INSTALL_APP" ]; then
  fail "refusing to install over symlink bundle entry $INSTALL_APP"
fi

# Never overwrite the live ~/Applications/HermesUsage.app from a non-canonical
# checkout (checking BOTH $SCRIPT_DIR and $SRC) unless explicitly allowed via
# HERMES_USAGE_ALLOW_LIVE_INSTALL=1 — covers install AND build destinations,
# trailing slashes, symlink aliases, AND case-insensitive APFS spellings (R1 #40, R2 #1).
if [ "${HERMES_USAGE_ALLOW_LIVE_INSTALL:-0}" != "1" ]; then
  if ! path_helper same "$SCRIPT_DIR" "$CANONICAL_PATH" \
     || ! path_helper same "$SRC" "$CANONICAL_PATH"; then
    if path_helper overlap "$INSTALL_APP" "$LIVE_APP_PATH"; then
      fail "refusing to install to live app destination $INSTALL_APP from non-canonical checkout (script=$SCRIPT_DIR, src=$SRC) — set HERMES_USAGE_INSTALL_DIR or HERMES_USAGE_ALLOW_LIVE_INSTALL=1"
    fi
    if path_helper overlap "$APP" "$LIVE_APP_PATH"; then
      fail "refusing to build into live app destination $APP from non-canonical checkout (script=$SCRIPT_DIR, src=$SRC) — set HERMES_USAGE_BUILD_DIR or HERMES_USAGE_ALLOW_LIVE_INSTALL=1"
    fi
  fi
fi

# Detect identical or overlapping build/install destinations before writing.
# Because symlinks at APP/INSTALL_APP are already rejected above, same-dir
# identity guarantees publishing once updates both paths.
SAME_DEST=0
if path_helper same "$BUILD_DIR_OUT" "$INSTALL_DIR"; then
  SAME_DEST=1
elif path_helper overlap "$APP" "$INSTALL_APP" \
  || path_helper overlap "$APP" "$INSTALL_DIR" \
  || path_helper overlap "$INSTALL_APP" "$BUILD_DIR_OUT"; then
  fail "unsafe overlapping build ($APP) and install ($INSTALL_APP) destinations"
fi

# ---- Validate ALL inputs and toolchain BEFORE altering any output --------
[ -f "$SRC/AutoUpdater.swift" ] || fail "Swift source not found at $SRC/AutoUpdater.swift"
[ -f "$SRC/HermesUsage.swift" ] || fail "Swift source not found at $SRC/HermesUsage.swift (set HERMES_USAGE_SRC?)"
[ -f "$SRC/HermesUsageApp.swift" ] || fail "Swift source not found at $SRC/HermesUsageApp.swift"
[ -f "$SRC/make_icon.py" ] || fail "Icon generator not found at $SRC/make_icon.py"
[ -f "$SRC/LICENSE" ] || fail "LICENSE not found at $SRC/LICENSE"
[ -f "$COLLECTOR_SRC/collector/hermes-usage.py" ] || fail "Collector not found at $COLLECTOR_SRC/collector/hermes-usage.py (set COLLECTOR_SRC?)"
[ -f "$COLLECTOR_SRC/hermes-usage-export/quota_io.py" ] || fail "quota_io.py not found at $COLLECTOR_SRC/hermes-usage-export/quota_io.py"
command -v xcrun >/dev/null 2>&1 || fail "xcrun not found — install Xcode command-line tools"
command -v "$PYTHON_BIN" >/dev/null 2>&1 || fail "Python interpreter '$PYTHON_BIN' not found"
"$PYTHON_BIN" -c 'import PIL' >/dev/null 2>&1 \
  || fail "Python interpreter '$PYTHON_BIN' cannot import Pillow (PIL) — install pillow or set PYTHON to an interpreter with Pillow"

# ---- Build and verify inside a private staging directory -----------------
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/hermes-usage-build.XXXXXX")"
ACTIVE_TMP_PARENT=""
cleanup_temps() {
  if [ -n "${ACTIVE_TMP_PARENT:-}" ] && [ -d "$ACTIVE_TMP_PARENT" ]; then
    rm -rf "$ACTIVE_TMP_PARENT" || echo "build.sh: warning: failed to remove sibling staging dir $ACTIVE_TMP_PARENT" >&2
  fi
  if [ -n "${STAGE_DIR:-}" ] && [ -d "$STAGE_DIR" ]; then
    rm -rf "$STAGE_DIR" || echo "build.sh: warning: failed to remove staging dir $STAGE_DIR" >&2
  fi
}
trap cleanup_temps EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

STAGE_APP="$STAGE_DIR/HermesUsage.app"
STAGE_CONTENTS="$STAGE_APP/Contents"
STAGE_BIN="$STAGE_CONTENTS/MacOS"
STAGE_RES="$STAGE_CONTENTS/Resources"
mkdir -p "$STAGE_BIN" "$STAGE_RES/collector" "$STAGE_RES/hermes-usage-export"

echo "==> Compiling Swift (release)..."
xcrun swiftc -O -parse-as-library \
  -target arm64-apple-macos13.0 \
  -framework SwiftUI -framework AppKit \
  "$SRC/AutoUpdater.swift" "$SRC/HermesUsage.swift" "$SRC/HermesUsageApp.swift" -o "$STAGE_BIN/HermesUsage"

echo "==> Packaging collector from $COLLECTOR_SRC..."
cp "$COLLECTOR_SRC/collector/hermes-usage.py" "$STAGE_RES/collector/hermes-usage.py"
cp "$COLLECTOR_SRC/hermes-usage-export/quota_io.py" "$STAGE_RES/hermes-usage-export/quota_io.py"
cp "$SRC/LICENSE" "$STAGE_RES/LICENSE"

EXTRA_PLIST_XML=""
if [ "$RELEASE_CHANNEL" = "release" ]; then
  EXTRA_PLIST_XML="${EXTRA_PLIST_XML}    <key>HermesUsageReleaseChannel</key><string>release</string>"$'\n'
fi
if [ -n "$EXPECTED_TEAM_ID" ]; then
  EXTRA_PLIST_XML="${EXTRA_PLIST_XML}    <key>HermesUsageExpectedTeamID</key><string>${EXPECTED_TEAM_ID}</string>"$'\n'
fi

echo "==> Writing Info.plist (version ${BUNDLE_SHORT_VERSION}, build ${BUNDLE_BUILD_VERSION})..."
cat > "$STAGE_CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Hermes Usage</string>
    <key>CFBundleDisplayName</key><string>Hermes Usage</string>
    <key>CFBundleIdentifier</key><string>ca.andrehugo.hermes-usage</string>
    <key>CFBundleVersion</key><string>${BUNDLE_BUILD_VERSION}</string>
    <key>CFBundleShortVersionString</key><string>${BUNDLE_SHORT_VERSION}</string>
    <key>CFBundleExecutable</key><string>HermesUsage</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>MIT — port of r0b0tlab/omarchy-hermes-usage</string>
    <key>NSAppleEventsUsageDescription</key><string>Hermes Usage uses Finder only as a fallback to complete in-place app updates when direct replacement is blocked by macOS permissions.</string>
${EXTRA_PLIST_XML}</dict>
</plist>
PLIST

echo "==> Building app icon..."
ICON_WORK="$STAGE_DIR/icon-work"
mkdir -p "$ICON_WORK"
cp "$SRC/make_icon.py" "$ICON_WORK/"
(
  cd "$ICON_WORK"
  "$PYTHON_BIN" make_icon.py
  rm -rf AppIcon.iconset && mkdir AppIcon.iconset
  cp icon_1024.png AppIcon.iconset/icon_512x512@2x.png
  sips -z 16 16 icon_1024.png --out AppIcon.iconset/icon_16x16.png >/dev/null 2>&1
  sips -z 32 32 icon_1024.png --out AppIcon.iconset/icon_16x16@2x.png >/dev/null 2>&1
  sips -z 32 32 icon_1024.png --out AppIcon.iconset/icon_32x32.png >/dev/null 2>&1
  sips -z 64 64 icon_1024.png --out AppIcon.iconset/icon_32x32@2x.png >/dev/null 2>&1
  sips -z 128 128 icon_1024.png --out AppIcon.iconset/icon_128x128.png >/dev/null 2>&1
  sips -z 256 256 icon_1024.png --out AppIcon.iconset/icon_128x128@2x.png >/dev/null 2>&1
  sips -z 256 256 icon_1024.png --out AppIcon.iconset/icon_256x256.png >/dev/null 2>&1
  sips -z 512 512 icon_1024.png --out AppIcon.iconset/icon_256x256@2x.png >/dev/null 2>&1
  sips -z 512 512 icon_1024.png --out AppIcon.iconset/icon_512x512.png >/dev/null 2>&1
  iconutil -c icns AppIcon.iconset -o AppIcon.icns
)
cp "$ICON_WORK/AppIcon.icns" "$STAGE_RES/AppIcon.icns"

echo "==> Ad-hoc codesigning..."
codesign --force --sign - "$STAGE_APP"

echo "==> Verifying..."
plutil -lint "$STAGE_CONTENTS/Info.plist" || fail "generated Info.plist failed plutil -lint"
STAMPED_SHORT="$(plutil -extract CFBundleShortVersionString raw "$STAGE_CONTENTS/Info.plist")"
STAMPED_BUILD="$(plutil -extract CFBundleVersion raw "$STAGE_CONTENTS/Info.plist")"
[ "$STAMPED_SHORT" = "$BUNDLE_SHORT_VERSION" ] \
  || fail "CFBundleShortVersionString readback mismatch: requested '$BUNDLE_SHORT_VERSION', bundle says '$STAMPED_SHORT'"
[ "$STAMPED_BUILD" = "$BUNDLE_BUILD_VERSION" ] \
  || fail "CFBundleVersion readback mismatch: requested '$BUNDLE_BUILD_VERSION', bundle says '$STAMPED_BUILD'"
[ -f "$STAGE_RES/LICENSE" ] || fail "LICENSE missing from staged bundle"
codesign --verify --deep --strict "$STAGE_APP" || fail "codesign --verify --deep --strict failed"
codesign --verify --deep "$STAGE_APP" && echo "signature OK"
file "$STAGE_BIN/HermesUsage"

# ---- Crash-safe publication via verified sibling copy + exact-path swap --
publish_bundle() {
  local src_app="$1"
  local dst_dir="$2"
  local dst_app="$dst_dir/HermesUsage.app"
  mkdir -p "$dst_dir" || fail "cannot create destination dir $dst_dir"
  if [ -L "$dst_app" ]; then
    fail "refusing to publish over symlink bundle entry $dst_app"
  fi

  local tmp_parent tmp_app
  tmp_parent="$(mktemp -d "$dst_dir/.HermesUsage.new.XXXXXX")" || fail "cannot create sibling staging dir in $dst_dir"
  ACTIVE_TMP_PARENT="$tmp_parent"
  tmp_app="$tmp_parent/HermesUsage.app"

  if ! /usr/bin/ditto -- "$src_app" "$tmp_app"; then
    rm -rf "$tmp_parent" || echo "build.sh: warning: failed to remove $tmp_parent" >&2
    ACTIVE_TMP_PARENT=""
    fail "failed to copy bundle into sibling staging dir under $dst_dir (previous bundle preserved)"
  fi
  if ! plutil -lint "$tmp_app/Contents/Info.plist" >/dev/null 2>&1 \
     || ! codesign --verify --deep --strict "$tmp_app" >/dev/null 2>&1; then
    rm -rf "$tmp_parent" || echo "build.sh: warning: failed to remove $tmp_parent" >&2
    ACTIVE_TMP_PARENT=""
    fail "copied sibling bundle failed verification under $dst_dir (previous bundle preserved)"
  fi

  # R4 #1: Serialize cooperating publishers per destination with flock, use
  # atomic renamex_np(RENAME_SWAP) when supported or exact-path os.rename(2)
  # (which NEVER nests inside an existing directory like mv(1)), and verify
  # exact destination inode before deleting any backup.
  local pub_rc=0
  "$PATH_PY" -I -B - "$dst_dir" "$tmp_parent" "$tmp_app" "$dst_app" <<'PY' || pub_rc=$?
import ctypes, errno, fcntl, os, shutil, stat, sys, tempfile

dst_dir, tmp_parent, tmp_app, dst_app = sys.argv[1:5]
RENAME_SWAP = 0x00000002

def inode_of(path):
    try:
        st = os.lstat(path)
        return (st.st_dev, st.st_ino)
    except OSError:
        return None

def safe_rmtree(path, label):
    if not os.path.exists(path) and not os.path.islink(path):
        return
    errors = []
    def onerror(func, p, exc_info):
        errors.append(f"{p}: {exc_info[1]}")
    shutil.rmtree(path, onerror=onerror)
    if errors:
        sys.stderr.write(f"build.sh: warning: failed to clean up {label} ({path}): {'; '.join(errors[:3])}\n")

def fail_msg(msg):
    sys.stderr.write(f"build.sh: {msg}\n")
    sys.exit(1)

lock_path = os.path.join(dst_dir, ".HermesUsage.publish.lock")
lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_CLOEXEC, 0o600)
try:
    fcntl.flock(lock_fd, fcntl.LOCK_EX)

    new_ino = inode_of(tmp_app)
    if new_ino is None:
        fail_msg(f"staged bundle disappeared before publish: {tmp_app}")

    try:
        st_dst = os.lstat(dst_app)
    except FileNotFoundError:
        st_dst = None

    if st_dst is not None and stat.S_ISLNK(st_dst.st_mode):
        safe_rmtree(tmp_parent, "sibling staging dir")
        fail_msg(f"refusing to publish over symlink bundle entry {dst_app}")

    if st_dst is None:
        # First install: exact-path rename(2) cannot nest if dst_app appears concurrently.
        try:
            os.rename(tmp_app, dst_app)
        except OSError as exc:
            safe_rmtree(tmp_parent, "sibling staging dir")
            fail_msg(f"failed to move new bundle into {dst_app}: {exc}")
        if inode_of(dst_app) != new_ino:
            safe_rmtree(tmp_parent, "sibling staging dir")
            fail_msg(f"published bundle could not be confirmed at exact destination {dst_app}")
        safe_rmtree(tmp_parent, "sibling staging dir")
        sys.exit(0)

    old_ino = (st_dst.st_dev, st_dst.st_ino)

    # Prefer macOS atomic directory exchange (RENAME_SWAP).
    libc = ctypes.CDLL("libSystem.B.dylib", use_errno=True)
    libc.renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    libc.renamex_np.restype = ctypes.c_int
    rc = libc.renamex_np(os.fsencode(tmp_app), os.fsencode(dst_app), RENAME_SWAP)
    if rc == 0:
        if inode_of(dst_app) != new_ino:
            fail_msg(f"atomic swap succeeded but new bundle not confirmed at {dst_app}; old copy kept in {tmp_parent}")
        safe_rmtree(tmp_parent, "swapped old bundle")
        sys.exit(0)

    err = ctypes.get_errno()
    if err not in (errno.ENOTSUP, errno.ENOSYS, errno.EINVAL):
        safe_rmtree(tmp_parent, "sibling staging dir")
        fail_msg(f"failed to atomically swap new bundle into {dst_app} (errno {err}; previous bundle untouched)")

    # Exact-path two-step rename fallback when RENAME_SWAP is unsupported.
    backup_parent = tempfile.mkdtemp(prefix=".HermesUsage.old.", dir=dst_dir)
    backup_app = os.path.join(backup_parent, "HermesUsage.app")
    try:
        os.rename(dst_app, backup_app)
    except OSError as exc:
        safe_rmtree(tmp_parent, "sibling staging dir")
        safe_rmtree(backup_parent, "backup dir")
        fail_msg(f"failed to move existing bundle aside at {dst_app}: {exc}")

    try:
        os.rename(tmp_app, dst_app)
    except OSError as exc:
        # Exact-path rollback: keep backup unless restored bundle is confirmed at dst_app.
        restored = False
        try:
            os.rename(backup_app, dst_app)
            restored = (inode_of(dst_app) == old_ino)
        except OSError:
            restored = False
        safe_rmtree(tmp_parent, "sibling staging dir")
        if restored:
            safe_rmtree(backup_parent, "backup dir")
            fail_msg(f"failed to replace {dst_app} ({exc}); previous bundle restored")
        else:
            fail_msg(f"failed to replace {dst_app} ({exc}) AND restore could not be confirmed — previous bundle retained at {backup_app}")

    if inode_of(dst_app) != new_ino:
        safe_rmtree(tmp_parent, "sibling staging dir")
        fail_msg(f"new bundle not confirmed at exact destination {dst_app} — previous bundle retained at {backup_app}")

    safe_rmtree(backup_parent, "backup dir")
    safe_rmtree(tmp_parent, "sibling staging dir")
finally:
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
    finally:
        os.close(lock_fd)
PY
  if [ "$pub_rc" -eq 0 ]; then
    ACTIVE_TMP_PARENT=""
  else
    exit "$pub_rc"
  fi
}

publish_bundle "$STAGE_APP" "$BUILD_DIR_OUT"

if [ "$SAME_DEST" -eq 1 ]; then
  echo "Built and installed (same destination): $APP"
else
  echo "==> Installing to $INSTALL_DIR..."
  publish_bundle "$STAGE_APP" "$INSTALL_DIR"
  echo "Installed: $INSTALL_APP"
fi
echo "NOTE: current target is arm64 (Apple Silicon) only."
