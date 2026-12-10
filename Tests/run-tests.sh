#!/bin/bash
# Test runner for Hermes Usage. Compiles the library portion of the app plus
# the Swift test suites into a temporary directory, runs the Python collector
# suite, packages and verifies throwaway bundles via build.sh (including
# version stamping, release channel, invalid-version rejection, relative paths,
# identical build/install destinations, and Pillow preflight preservation),
# and asserts that the repository's git status is unchanged from baseline.
set -euo pipefail

ORIG_PWD="$(pwd)"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"

# #20 + R2 #13: Capture baseline git status FIRST, before any temp/build dir
# resolution or creation.
BASELINE_STATUS="$(git -C "$REPO_ROOT" status --porcelain)" || { echo "FAIL: baseline git status failed" >&2; exit 1; }

# R2 #13: Physically resolve paths (including symlink ancestors and APFS case
# behavior) and reject any directory equal to or inside REPO_ROOT — applied to
# BOTH explicit TEST_BUILD_DIR and default TMPDIR BEFORE mkdir or mktemp.
resolve_and_check_outside_repo() {
  local raw="$1"
  /usr/bin/python3 -I -B - "$ORIG_PWD" "$REPO_ROOT" "$raw" <<'PY'
import fcntl, os, stat, sys

F_GETPATH = 50
PC_CASE_SENSITIVE = 11
orig_pwd, repo_root, raw = sys.argv[1], sys.argv[2], sys.argv[3]

def canon_key(p: str) -> tuple[str, str]:
    anchored = p if os.path.isabs(p) else os.path.join(orig_pwd, p)
    real = os.path.realpath(anchored)
    probe = real
    tail: list[str] = []
    while not os.path.exists(probe):
        parent, base = os.path.split(probe)
        if parent == probe:
            break
        if base:
            tail.append(base)
        probe = parent
    anc = probe
    case_sensitive = False
    if os.path.exists(probe):
        try:
            st = os.stat(probe)
        except OSError:
            st = None
        if st is not None:
            if tail and not stat.S_ISDIR(st.st_mode):
                sys.stderr.write(f"FAIL: invalid path '{p}' — non-directory ancestor '{probe}'\n")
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
                            anc = got
                    finally:
                        os.close(fd)
                except (OSError, ValueError):
                    pass
        try:
            case_sensitive = (os.pathconf(probe, PC_CASE_SENSITIVE) == 1)
        except OSError:
            case_sensitive = False
    full = os.path.normpath(os.path.join(anc, *reversed(tail)) if tail else anc)
    return full, (full if case_sensitive else full.casefold())

full_target, key_target = canon_key(raw)
full_repo, key_repo = canon_key(repo_root)
if key_target == key_repo or key_target.startswith(key_repo.rstrip("/") + "/"):
    sys.stderr.write(
        f"FAIL: test build/temp directory ({full_target}) resolves inside repository root ({full_repo})\n"
    )
    sys.exit(1)
print(full_target)
PY
}

# R3 #5: Validate TMPDIR independently of TEST_BUILD_DIR and export the verified
# external temporary root so child commands (build.sh, Swift, Python) never write
# into the repository via an inherited in-repo TMPDIR.
VERIFIED_TMPDIR="$(resolve_and_check_outside_repo "${TMPDIR:-/tmp}")"
export TMPDIR="$VERIFIED_TMPDIR"

RUNNER_OWNED_BUILD_DIR=0
if [ -n "${TEST_BUILD_DIR:-}" ]; then
  BUILD_DIR="$(resolve_and_check_outside_repo "$TEST_BUILD_DIR")"
  mkdir -p "$BUILD_DIR"
else
  BUILD_DIR="$(mktemp -d "${VERIFIED_TMPDIR%/}/hu-tests.XXXXXX")"
  RUNNER_OWNED_BUILD_DIR=1
fi

cleanup() {
  if [ "$RUNNER_OWNED_BUILD_DIR" -eq 1 ] && [ -n "${BUILD_DIR:-}" ] && [ -d "$BUILD_DIR" ]; then
    rm -rf "$BUILD_DIR"
  fi
}
trap cleanup EXIT

cd "$REPO_ROOT"

# Pick a Pillow-capable Python interpreter for build.sh packaging tests when PYTHON is unset.
TEST_PYTHON="${PYTHON:-}"
if [ -z "$TEST_PYTHON" ]; then
  if command -v python3 >/dev/null 2>&1 && python3 -c 'import PIL' >/dev/null 2>&1; then
    TEST_PYTHON="$(command -v python3)"
  elif [ -x /usr/bin/python3 ] && /usr/bin/python3 -c 'import PIL' >/dev/null 2>&1; then
    TEST_PYTHON="/usr/bin/python3"
  else
    TEST_PYTHON="python3"
  fi
fi

echo "==> Typecheck (library + app)"
xcrun swiftc -typecheck -parse-as-library -target arm64-apple-macos13.0 \
  -framework SwiftUI -framework AppKit \
  AutoUpdater.swift HermesUsage.swift HermesUsageApp.swift

echo "==> Running Python collector regression tests"
/usr/bin/python3 -I -B Tests/collector_tests.py

echo "==> Building AutoUpdater tests"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
  -framework AppKit \
  AutoUpdater.swift Tests/AutoUpdaterTests.swift -o "$BUILD_DIR/autoupdatertests"
"$BUILD_DIR/autoupdatertests"

echo "==> Building R1 lifecycle tests (real subprocess executor)"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
  -framework SwiftUI -framework AppKit \
  AutoUpdater.swift HermesUsage.swift Tests/R1LifecycleTests.swift -o "$BUILD_DIR/r1tests"
"$BUILD_DIR/r1tests"

echo "==> Building I2 contract/lifecycle tests (scripted executor)"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
  -framework SwiftUI -framework AppKit \
  AutoUpdater.swift HermesUsage.swift Tests/I2ContractTests.swift -o "$BUILD_DIR/i2tests"
"$BUILD_DIR/i2tests"

echo "==> Building About version identity tests (t_c9ec490a + #14)"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
  -framework SwiftUI -framework AppKit \
  AutoUpdater.swift HermesUsage.swift Tests/AboutVersionTests.swift -o "$BUILD_DIR/abouttests"
"$BUILD_DIR/abouttests"

echo "==> Bundle validation (repo-owned collector; build + install redirected; repo untouched)"
# #19: Explicitly unset version/channel/collector override env vars so the
# default-version probe reliably exercises untagged defaults.
env -u HERMES_USAGE_SHORT_VERSION \
    -u HERMES_USAGE_BUILD_VERSION \
    -u HERMES_USAGE_RELEASE_CHANNEL \
    -u COLLECTOR_SRC \
    PYTHON="$TEST_PYTHON" \
    HERMES_USAGE_BUILD_DIR="$BUILD_DIR/pkg" \
    HERMES_USAGE_INSTALL_DIR="$BUILD_DIR/install" \
    ./build.sh > "$BUILD_DIR/bundle-build.log" 2>&1 || {
      echo "build.sh failed during test packaging:"; tail -20 "$BUILD_DIR/bundle-build.log"; exit 1;
    }
APP="$BUILD_DIR/pkg/HermesUsage.app"
plutil -lint "$APP/Contents/Info.plist"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -1
test -d "$BUILD_DIR/install/HermesUsage.app" || { echo "FAIL: redirected install produced no bundle"; exit 1; }
plutil -lint "$BUILD_DIR/install/HermesUsage.app/Contents/Info.plist"
test -f "$APP/Contents/Resources/LICENSE" || { echo "FAIL: LICENSE missing from packaged bundle (#43)"; exit 1; }
cmp -s LICENSE "$APP/Contents/Resources/LICENSE" || { echo "FAIL: packaged LICENSE differs from repo LICENSE"; exit 1; }

echo "==> Version & release-channel stamping (t_b2280a32 + #14)"
BUNDLED_SHORT="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
BUNDLED_BUILD="$(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist")"
[ "$BUNDLED_SHORT" = "0.0.0" ] \
  || { echo "FAIL: untagged build claims version $BUNDLED_SHORT, expected 0.0.0"; exit 1; }
[[ "$BUNDLED_BUILD" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] \
  || { echo "FAIL: untagged build version '$BUNDLED_BUILD' is not numeric"; exit 1; }
if plutil -extract HermesUsageReleaseChannel raw "$APP/Contents/Info.plist" >/dev/null 2>&1; then
  echo "FAIL: untagged build must not set HermesUsageReleaseChannel"; exit 1
fi

# Explicit version args WITHOUT release channel -> versioned local/probe build
env -u HERMES_USAGE_RELEASE_CHANNEL \
    -u COLLECTOR_SRC \
    PYTHON="$TEST_PYTHON" \
    HERMES_USAGE_BUILD_DIR="$BUILD_DIR/pkg2" \
    HERMES_USAGE_INSTALL_DIR="$BUILD_DIR/install2" \
    ./build.sh 1.2.3 77 > "$BUILD_DIR/bundle-build2.log" 2>&1 \
    || { echo "build.sh failed with explicit version args:"; tail -20 "$BUILD_DIR/bundle-build2.log"; exit 1; }
STAMPED_SHORT="$(plutil -extract CFBundleShortVersionString raw "$BUILD_DIR/pkg2/HermesUsage.app/Contents/Info.plist")"
STAMPED_BUILD="$(plutil -extract CFBundleVersion raw "$BUILD_DIR/pkg2/HermesUsage.app/Contents/Info.plist")"
[ "$STAMPED_SHORT" = "1.2.3" ] || { echo "FAIL: requested 1.2.3, plist says '$STAMPED_SHORT'"; exit 1; }
[ "$STAMPED_BUILD" = "77" ] || { echo "FAIL: requested build 77, plist says '$STAMPED_BUILD'"; exit 1; }
if plutil -extract HermesUsageReleaseChannel raw "$BUILD_DIR/pkg2/HermesUsage.app/Contents/Info.plist" >/dev/null 2>&1; then
  echo "FAIL: non-release versioned build must not set HermesUsageReleaseChannel"; exit 1
fi

# Explicit version args WITH HERMES_USAGE_RELEASE_CHANNEL=release + arg precedence over env vars
env -u COLLECTOR_SRC \
    PYTHON="$TEST_PYTHON" \
    HERMES_USAGE_BUILD_DIR="$BUILD_DIR/pkg3" \
    HERMES_USAGE_INSTALL_DIR="$BUILD_DIR/install3" \
    HERMES_USAGE_SHORT_VERSION=9.9.9 \
    HERMES_USAGE_BUILD_VERSION=99 \
    HERMES_USAGE_RELEASE_CHANNEL=release \
    ./build.sh 1.2.3 77 > "$BUILD_DIR/bundle-build3.log" 2>&1 \
    || { echo "build.sh failed with env+args precedence probe:"; tail -20 "$BUILD_DIR/bundle-build3.log"; exit 1; }
PREC_SHORT="$(plutil -extract CFBundleShortVersionString raw "$BUILD_DIR/pkg3/HermesUsage.app/Contents/Info.plist")"
PREC_BUILD="$(plutil -extract CFBundleVersion raw "$BUILD_DIR/pkg3/HermesUsage.app/Contents/Info.plist")"
PREC_CHAN="$(plutil -extract HermesUsageReleaseChannel raw "$BUILD_DIR/pkg3/HermesUsage.app/Contents/Info.plist")"
[ "$PREC_SHORT" = "1.2.3" ] || { echo "FAIL: env var overrode explicit short version ($PREC_SHORT)"; exit 1; }
[ "$PREC_BUILD" = "77" ] || { echo "FAIL: env var overrode explicit build version ($PREC_BUILD)"; exit 1; }
[ "$PREC_CHAN" = "release" ] || { echo "FAIL: expected HermesUsageReleaseChannel=release, got '$PREC_CHAN'"; exit 1; }

# #18: Invalid-version probes run in the same valid environment with fresh paths,
# asserting nonzero status, specific version diagnostic, and zero bundle writes.
BAD_IDX=0
for BAD in "1.2.3-beta" "dev" "1.2" "v1.2.3"; do
  BAD_IDX=$((BAD_IDX + 1))
  BAD_BUILD="$BUILD_DIR/pkg-bad-$BAD_IDX"
  BAD_INST="$BUILD_DIR/install-bad-$BAD_IDX"
  BAD_LOG="$BUILD_DIR/bad-$BAD_IDX.log"
  if env -u HERMES_USAGE_SHORT_VERSION -u HERMES_USAGE_BUILD_VERSION -u HERMES_USAGE_RELEASE_CHANNEL -u COLLECTOR_SRC \
       PYTHON="$TEST_PYTHON" \
       HERMES_USAGE_BUILD_DIR="$BAD_BUILD" \
       HERMES_USAGE_INSTALL_DIR="$BAD_INST" \
       ./build.sh "$BAD" >"$BAD_LOG" 2>&1; then
    echo "FAIL: build.sh accepted invalid short version '$BAD'"; exit 1
  fi
  grep -qF "invalid CFBundleShortVersionString" "$BAD_LOG" \
    || { echo "FAIL: invalid version '$BAD' failed for wrong reason:"; cat "$BAD_LOG"; exit 1; }
  [ ! -e "$BAD_BUILD/HermesUsage.app" ] && [ ! -e "$BAD_INST/HermesUsage.app" ] \
    || { echo "FAIL: invalid version '$BAD' wrote bundle artifacts"; exit 1; }
done

# Also verify invalid build version and invalid release channel on 0.0.0
BAD_LOG="$BUILD_DIR/bad-buildver.log"
if env -u COLLECTOR_SRC PYTHON="$TEST_PYTHON" \
     HERMES_USAGE_BUILD_DIR="$BUILD_DIR/pkg-bad-bv" \
     HERMES_USAGE_INSTALL_DIR="$BUILD_DIR/install-bad-bv" \
     ./build.sh 1.2.3 "1.2.3.4" >"$BAD_LOG" 2>&1; then
  echo "FAIL: build.sh accepted invalid CFBundleVersion '1.2.3.4'"; exit 1
fi
grep -qF "invalid CFBundleVersion" "$BAD_LOG" \
  || { echo "FAIL: invalid CFBundleVersion failed for wrong reason:"; cat "$BAD_LOG"; exit 1; }

BAD_LOG="$BUILD_DIR/bad-channel.log"
if env -u COLLECTOR_SRC PYTHON="$TEST_PYTHON" \
     HERMES_USAGE_BUILD_DIR="$BUILD_DIR/pkg-bad-ch" \
     HERMES_USAGE_INSTALL_DIR="$BUILD_DIR/install-bad-ch" \
     HERMES_USAGE_RELEASE_CHANNEL=release \
     ./build.sh 0.0.0 1 >"$BAD_LOG" 2>&1; then
  echo "FAIL: build.sh accepted release channel with 0.0.0"; exit 1
fi
grep -qF "invalid HERMES_USAGE_RELEASE_CHANNEL" "$BAD_LOG" \
  || { echo "FAIL: invalid release channel failed for wrong reason:"; cat "$BAD_LOG"; exit 1; }

echo "==> build.sh safety probes (#37 relative paths, #38 git -C, #39 same dest, #41 Pillow preflight)"
# #37 + #38: invoke build.sh from a non-repo CWD with relative build/install paths
REL_WORK="$BUILD_DIR/rel-cwd"
mkdir -p "$REL_WORK"
(
  cd "$REL_WORK"
  env -u HERMES_USAGE_SHORT_VERSION -u HERMES_USAGE_BUILD_VERSION -u HERMES_USAGE_RELEASE_CHANNEL -u COLLECTOR_SRC \
    PYTHON="$TEST_PYTHON" \
    HERMES_USAGE_BUILD_DIR="rel-out" \
    HERMES_USAGE_INSTALL_DIR="rel-out" \
    "$REPO_ROOT/build.sh" > "$BUILD_DIR/rel-same.log" 2>&1
) || { echo "FAIL: relative-path / identical-dest build failed:"; tail -20 "$BUILD_DIR/rel-same.log"; exit 1; }
test -x "$REL_WORK/rel-out/HermesUsage.app/Contents/MacOS/HermesUsage" \
  || { echo "FAIL: identical build/install destination removed the finished bundle (#39)"; exit 1; }
REL_BUILD_NUM="$(plutil -extract CFBundleVersion raw "$REL_WORK/rel-out/HermesUsage.app/Contents/Info.plist")"
[ "$REL_BUILD_NUM" = "$BUNDLED_BUILD" ] \
  || { echo "FAIL: #38 fallback build iteration from outside repo ($REL_BUILD_NUM != $BUNDLED_BUILD)"; exit 1; }

# #41: Pillow preflight failure must NOT delete an existing bundle
FAKE_PY="$BUILD_DIR/no-pil-python.sh"
cat > "$FAKE_PY" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$FAKE_PY"
SENTINEL="$REL_WORK/rel-out/HermesUsage.app/Contents/Resources/.keep-sentinel"
touch "$SENTINEL"
if env -u COLLECTOR_SRC PYTHON="$FAKE_PY" \
     HERMES_USAGE_BUILD_DIR="$REL_WORK/rel-out" \
     HERMES_USAGE_INSTALL_DIR="$REL_WORK/rel-out" \
     ./build.sh > "$BUILD_DIR/no-pil.log" 2>&1; then
  echo "FAIL: build.sh succeeded without Pillow"; exit 1
fi
grep -qF "cannot import Pillow" "$BUILD_DIR/no-pil.log" \
  || { echo "FAIL: Pillow preflight diagnostic missing:"; cat "$BUILD_DIR/no-pil.log"; exit 1; }
test -f "$SENTINEL" \
  || { echo "FAIL: #41 failed Pillow preflight deleted existing bundle"; exit 1; }

# R2 #4: Symlink at final bundle entry must be rejected (never unlinked while leaving target stale)
SYM_BUILD="$BUILD_DIR/sym-build"
SYM_INST="$BUILD_DIR/sym-inst"
mkdir -p "$SYM_BUILD" "$SYM_INST"
cp -R "$REL_WORK/rel-out/HermesUsage.app" "$SYM_INST/HermesUsage.app"
ln -s "$SYM_INST/HermesUsage.app" "$SYM_BUILD/HermesUsage.app"
if env -u COLLECTOR_SRC PYTHON="$TEST_PYTHON" \
     HERMES_USAGE_BUILD_DIR="$SYM_BUILD" \
     HERMES_USAGE_INSTALL_DIR="$SYM_INST" \
     ./build.sh > "$BUILD_DIR/sym-entry.log" 2>&1; then
  echo "FAIL: R2 #4 build.sh allowed symlink bundle entry"; exit 1
fi
grep -qF "refusing to build over symlink bundle entry" "$BUILD_DIR/sym-entry.log" \
  || { echo "FAIL: R2 #4 wrong diagnostic:"; cat "$BUILD_DIR/sym-entry.log"; exit 1; }
test -L "$SYM_BUILD/HermesUsage.app" \
  || { echo "FAIL: R2 #4 symlink bundle entry was modified/deleted"; exit 1; }

# R2 #1 + R3 #7: Live-app guard from non-canonical checkout. Always test exact
# $HOME/Applications, and test the lowercase alias ONLY when the test volume is
# case-insensitive (i.e. Applications and applications actually alias).
NONCANON="$BUILD_DIR/noncanon-clone"
FAKE_HOME="$BUILD_DIR/fake-home"
mkdir -p "$NONCANON" "$FAKE_HOME/Applications"
cp "$REPO_ROOT/build.sh" "$NONCANON/build.sh"
chmod +x "$NONCANON/build.sh"
if HOME="$FAKE_HOME" HERMES_USAGE_SRC="$REPO_ROOT" PYTHON="$TEST_PYTHON" \
     HERMES_USAGE_BUILD_DIR="$BUILD_DIR/nc-out-exact" \
     HERMES_USAGE_INSTALL_DIR="$FAKE_HOME/Applications" \
     "$NONCANON/build.sh" > "$BUILD_DIR/live-exact.log" 2>&1; then
  echo "FAIL: non-canonical checkout bypassed exact live-app guard"; exit 1
fi
grep -qF "refusing to install to live app destination" "$BUILD_DIR/live-exact.log" \
  || { echo "FAIL: exact live-app guard wrong diagnostic:"; cat "$BUILD_DIR/live-exact.log"; exit 1; }

if /usr/bin/python3 -I -B - "$FAKE_HOME/Applications" "$FAKE_HOME/applications" <<'PY'
import os, sys
a, b = sys.argv[1], sys.argv[2]
sys.exit(0 if (os.path.exists(b) and os.path.samefile(a, b)) else 1)
PY
then
  if HOME="$FAKE_HOME" HERMES_USAGE_SRC="$REPO_ROOT" PYTHON="$TEST_PYTHON" \
       HERMES_USAGE_BUILD_DIR="$BUILD_DIR/nc-out" \
       HERMES_USAGE_INSTALL_DIR="$FAKE_HOME/applications" \
       "$NONCANON/build.sh" > "$BUILD_DIR/apfs-case.log" 2>&1; then
    echo "FAIL: R2 #1 non-canonical checkout bypassed live-app guard via lowercase applications"; exit 1
  fi
  grep -qF "refusing to install to live app destination" "$BUILD_DIR/apfs-case.log" \
    || { echo "FAIL: R2 #1 wrong diagnostic:"; cat "$BUILD_DIR/apfs-case.log"; exit 1; }
fi

echo "build.sh safety probes OK"

echo "==> Repository-cleanliness assertion (#20 baseline comparison)"
AFTER_STATUS="$(git status --porcelain)" || { echo "FAIL: post-run git status failed" >&2; exit 1; }
if [ "$AFTER_STATUS" != "$BASELINE_STATUS" ]; then
  echo "FAIL: test run mutated the repository working tree:"
  echo "--- baseline ---"
  printf '%s\n' "$BASELINE_STATUS"
  echo "--- after ---"
  printf '%s\n' "$AFTER_STATUS"
  exit 1
fi
echo "git status unchanged from baseline ✓ — repository untouched"

echo
echo "ALL TEST SUITES PASSED"
