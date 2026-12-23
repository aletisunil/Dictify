#!/bin/bash
# Verifies end to end, in the real Dock and the real settings window:
#
#   Dock          with "Show App in Dock" off, the icon stays away however the
#                 app is opened: menu bar, or Finder/Spotlight while it runs.
#                 With the setting on, the icon stays when the window closes.
#   Experimental  the two pages are in the sidebar only while "Enable
#                 Experimental Features" is on, training mode does not run
#                 while it is off, and an update leaves it on for someone who
#                 already uses one of the features.
#
# It runs a renamed copy of the Debug build with its own bundle identifier, so
# it does not touch the settings of Dictify or Dictify Debug, and both can stay
# open. The copy has no Microphone or Accessibility access and needs none.
#
# Needs: the Debug build, an unlocked screen, and Accessibility access for the
# terminal. Leave the Mac alone for the minute it takes. With a Parakeet model
# in the Debug build's storage it also checks that training mode starts.
#
# Usage: scripts/verify-dock-and-experimental.sh
#        DICTIFY_APP=/path/to/Dictify\ Debug.app scripts/verify-dock-and-experimental.sh
# The report and screenshots are in $TMPDIR/dictify-dock-and-experimental/

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APP="${DICTIFY_APP:-$PWD/build-debug/Build/Products/Debug/Dictify Debug.app}"
WORK="${TMPDIR:-/tmp}/dictify-dock-and-experimental"
NAME="DictifyDockCheck"
DOMAIN="com.dictify.app.dockcheck"
COPY="$WORK/$NAME.app"
MODELS="$HOME/Library/Application Support/Dictify-Debug/SpeechModels"

pass=0 fail=0
check() { if [ "$2" = "$3" ]; then printf '  PASS  %s\n' "$1"; pass=$((pass+1));
          else printf '  FAIL  %s (expected "%s", got "%s")\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }
note()  { printf '        %s\n' "$1"; }
die()   { printf 'ABORT: %b\n' "$1" >&2; exit 2; }

[ -d "$APP" ] || die "no Debug build at $APP - run: xcodebuild -project Dictify.xcodeproj -scheme Dictify -configuration Debug -derivedDataPath build-debug CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO build"
ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | grep -q true && die "the screen is locked"

rm -rf "$WORK"; mkdir -p "$WORK" || die "cannot make $WORK"
exec > >(tee "$WORK/report.txt") 2>&1
xcrun swiftc -O scripts/fixtures/dock-visibility/axui.swift -o "$WORK/axui" 2>"$WORK/build.txt" \
    || { cat "$WORK/build.txt"; die "could not build the fixture"; }

cp -Rc "$APP" "$COPY" || die "could not copy the app"
mv "$COPY/Contents/MacOS/Dictify Debug" "$COPY/Contents/MacOS/$NAME" || die "unexpected executable name"
for key in CFBundleExecutable CFBundleName CFBundleDisplayName; do
    plutil -replace "$key" -string "$NAME" "$COPY/Contents/Info.plist"
done
plutil -replace CFBundleIdentifier -string "$DOMAIN" "$COPY/Contents/Info.plist"
codesign --force --sign - "$COPY" 2>/dev/null || die "could not sign the copy"

stop_app() {
    pkill -x "$NAME" 2>/dev/null
    for _ in $(seq 1 50); do pgrep -x "$NAME" >/dev/null || return 0; sleep 0.1; done
}
cleanup() {
    stop_app
    defaults delete "$DOMAIN" >/dev/null 2>&1
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$COPY" 2>/dev/null
    rm -rf "$COPY"
}
trap cleanup EXIT

ax() { "$WORK/axui" "$@" 2>/dev/null; }
# Waits up to 10 s for `axui <args>` to print $1, then prints what it said.
settle() {
    local want="$1" got=""; shift
    for _ in $(seq 1 50); do got=$(ax "$@"); [ "$got" = "$want" ] && break; sleep 0.2; done
    echo "$got"
}
dock()    { sleep 1; ax dock "$NAME"; }   # the Dock animates tiles in and out
pid()     { pgrep -x "$NAME"; }
close_window() { ax close "$NAME"; settle 0 windows "$NAME" >/dev/null; }
# How many of the two rows show. The section title above them is in capitals.
pages()   { ax sidebar "$NAME" | grep -cxE "Experimental|Training Data"; }
await_pages() { local n=""; for _ in $(seq 1 25); do n=$(pages); [ "$n" = "$1" ] && break; sleep 0.2; done; echo "$n"; }
# Only the app's own window: the rest of the screen is the user's.
shot()    { local id; id=$(ax windowid "$NAME") && screencapture -x -o -l "$id" "$WORK/$1.png"; }

# start <key> <bool> ... : launches with exactly these settings.
start() {
    stop_app
    defaults delete "$DOMAIN" >/dev/null 2>&1
    defaults write "$DOMAIN" hasCompletedOnboarding -bool YES
    defaults write "$DOMAIN" SUEnableAutomaticChecks -bool NO
    defaults write "$DOMAIN" middleMouseEnabled -bool NO
    while [ $# -gt 0 ]; do defaults write "$DOMAIN" "$1" -bool "$2"; shift 2; done
    # -F drops the saved window state. With it, macOS reports the launch as a
    # restore, and Dictify stays in the menu bar on those.
    open -F "$COPY"
    [ "$(settle 1 windows "$NAME")" = 1 ] || die "the app opened no window"
}

echo "Dock icon and experimental features, end to end"
echo
echo "Show App in Dock: off"
start showInDock NO
check "launch: no Dock icon" no "$(dock)"
close_window
ax menu "$NAME" "Open Dictify"
check "Open Dictify in the menu bar: the window opens" 1 "$(settle 1 windows "$NAME")"
check "  no Dock icon" no "$(dock)"
close_window
check "  window closed: no Dock icon" no "$(dock)"
osascript -e 'tell application "Finder" to activate'
open "$COPY"
check "app opened while it runs: the window opens" 1 "$(settle 1 windows "$NAME")"
check "  in front of the other apps" "$NAME" "$(settle "$NAME" front)"
check "  no Dock icon" no "$(dock)"
close_window
check "  window closed: no Dock icon" no "$(dock)"
open "$COPY"; settle 1 windows "$NAME" >/dev/null
osascript -e 'tell application "Finder"
    activate
    make new Finder window
end tell' >/dev/null
settle Finder front >/dev/null
open "$COPY"
check "app opened with its window behind Finder: comes to the front" "$NAME" "$(settle "$NAME" front)"
check "  no Dock icon" no "$(dock)"
osascript -e 'tell application "Finder" to close front window' >/dev/null

echo
echo "Changing Show App in Dock in General"
ax select "$NAME" General; settle 0 switch "$NAME" "Show App in Dock" >/dev/null
ax press "$NAME" "Show App in Dock"
check "switched on: Dock icon" yes "$(dock)"
PID=$(pid)
close_window
check "  window closed: the icon stays" yes "$(dock)"
if [ "$(pid)" != "$PID" ]; then
    # Some utilities quit an app when its last window closes.
    by=$(/usr/bin/log show --last 1m --predicate "eventMessage CONTAINS \"$DOMAIN\" AND eventMessage CONTAINS[c] \"quitting\"" --style compact 2>/dev/null | grep -o 'Df [^[]*' | head -1)
    note "quit by another app on this Mac: ${by#Df }"
fi
check "  still the same process" "$PID" "$(pid)"
open "$COPY"
check "  app opened: the window opens" 1 "$(settle 1 windows "$NAME")"
check "  Dock icon" yes "$(dock)"
ax select "$NAME" General; settle 1 switch "$NAME" "Show App in Dock" >/dev/null
ax press "$NAME" "Show App in Dock"
check "switched off: no Dock icon" no "$(dock)"

echo
echo "Enable Experimental Features"
start showInDock NO
check "new user: the pages are hidden" 0 "$(await_pages 0)"
shot sidebar-off
ax select "$NAME" General
check "  the switch is off" 0 "$(settle 0 switch "$NAME" "Enable Experimental Features")"
ax press "$NAME" "Enable Experimental Features"
check "switched on: both pages show" 2 "$(await_pages 2)"
shot sidebar-on
ax press "$NAME" "Enable Experimental Features"
check "switched off: both are hidden again" 0 "$(await_pages 0)"

for key in stickEnabled trainingDataCollectionEnabled; do
    # The stick is only looked for with Accessibility access, which the copy
    # does not have, so this asks for no Bluetooth permission.
    start showInDock NO "$key" YES
    check "update with $key on: the pages stay" 2 "$(await_pages 2)"
done
start showInDock NO trainingDataCollectionEnabled YES experimentalFeaturesEnabled NO
check "switched off earlier with training mode on: the pages stay hidden" 0 "$(await_pages 0)"
if [ -n "$(ls "$MODELS" 2>/dev/null)" ]; then
    # Training mode loads the downloaded models; nothing else does here, as
    # the main model is Whisper.
    loads() { /usr/bin/log show --last 2m --info --predicate "processIdentifier == $(pid) AND eventMessage BEGINSWITH \"Speech model loaded\"" --style compact 2>/dev/null | grep -c "Speech model loaded"; }
    check "  training mode does not run" 0 "$(loads)"
    ax select "$NAME" General; settle 0 switch "$NAME" "Enable Experimental Features" >/dev/null
    ax press "$NAME" "Enable Experimental Features"
    n=0; for _ in $(seq 1 30); do n=$(loads); [ "$n" -gt 0 ] && break; sleep 1; done
    check "  switched on: training mode runs again" yes "$([ "$n" -gt 0 ] && echo yes || echo no)"
fi

echo
[ "$fail" = 0 ] && echo "PASS - $pass checks" || echo "FAIL - $fail of $((pass + fail)) checks failed"
echo "Report: $WORK/report.txt"
exit "$((fail > 0))"
