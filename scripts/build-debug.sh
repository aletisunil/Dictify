#!/bin/bash
# Builds the signed Debug app that the verify-*.sh scripts run. Use this and
# not xcodebuild by hand.
#
# macOS ties the Microphone and Accessibility grants, and access to the Groq
# key in the Keychain, to the app's signature. An unsigned build gets a new
# identity each time the code changes, so macOS drops the grants or stops the
# app behind a password prompt. A build signed with the Apple Development
# certificate keeps one identity.
#
# Usage: scripts/build-debug.sh                build, then check the result
#        scripts/build-debug.sh --check [app]  only check an app, build nothing
#
# To compare old and new code, build the old code, then copy the app and pass
# the copy to a verify script. The copy keeps its signature:
#        cp -Rc "build-debug/Build/Products/Debug/Dictify Debug.app" <folder>
#        DICTIFY_APP="<folder>/Dictify Debug.app" scripts/verify-<name>.sh
#
# Exit status: 0 the app is ready, 1 the build failed, 2 the app cannot be used.
# The full build log is build-debug/build.log.

set -uo pipefail

IDENTIFIER="com.dictify.app.debug"
DERIVED="build-debug"
APP="$DERIVED/Build/Products/Debug/Dictify Debug.app"
LOG="$DERIVED/build.log"

die() { printf 'ABORT: %s\n' "$2" >&2; exit "$1"; }

# Stops unless $1 is a Debug app that keeps its identity and can run alone.
check_app() {
    local app="$1"
    [ -d "$app" ] || die 2 "no Debug build at $app - run: scripts/build-debug.sh"
    # Without ENABLE_DEBUG_DYLIB=NO the executable is a stub, and it exits as
    # soon as the shell that started it does.
    if compgen -G "$app/Contents/MacOS/*.debug.dylib" >/dev/null; then
        die 2 "$app is Xcode's debug stub, which does not run from a script - run: scripts/build-debug.sh"
    fi
    codesign --verify "$app" 2>/dev/null \
        || die 2 "$app has no valid signature - run: scripts/build-debug.sh"
    codesign --verify -R "=identifier \"$IDENTIFIER\" and anchor apple generic" "$app" 2>/dev/null \
        || die 2 "$app is not signed with an Apple certificate as $IDENTIFIER, so macOS would drop its permissions - run: scripts/build-debug.sh"
}

# The rule macOS uses to decide that a new build is the same app.
identity() { codesign -d -r- "$1" 2>/dev/null | sed -n 's/^.*designated => //p'; }

case "${1:-}" in
    --check)
        # Before the cd below, so that a relative path means what the caller meant.
        if [ $# -gt 1 ]; then check_app "$2"; exit 0; fi
        cd "$(dirname "$0")/.." || exit 2
        check_app "$APP"; exit 0 ;;
    "") ;;
    *) die 2 "unknown option $1 - usage: scripts/build-debug.sh [--check [app]]" ;;
esac

cd "$(dirname "$0")/.." || exit 2
mkdir -p "$DERIVED" || exit 2
before=$(identity "$APP")

echo "Building Dictify Debug (log: $LOG)"
# CODE_SIGNING_ALLOWED is set here so that a value from the caller's
# environment cannot turn signing off.
if ! xcodebuild -project Dictify.xcodeproj -scheme Dictify -configuration Debug \
        -derivedDataPath "$DERIVED" \
        CODE_SIGNING_ALLOWED=YES ENABLE_DEBUG_DYLIB=NO build >"$LOG" 2>&1; then
    grep -E "error:|errSec" "$LOG" | sort -u | head -20 >&2 || tail -20 "$LOG" >&2
    if grep -qE "No signing certificate|No Account for Team|requires a development team|errSec" "$LOG"; then
        echo "This build needs the project's Apple Development certificate, in an unlocked login keychain." >&2
    fi
    [ -d "$APP" ] && echo "The app in $DERIVED is from an earlier build. Do not test it." >&2
    die 1 "the build failed - see $LOG"
fi
check_app "$APP"

after=$(identity "$APP")
if [ -n "$before" ] && [ "$before" != "$after" ]; then
    echo "NOTE: the signer changed since the last build. macOS can ask for Microphone, Accessibility and Keychain access again."
fi
echo "Ready: $APP"
