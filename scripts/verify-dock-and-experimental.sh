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
# Usage: scripts/verify-dock-and-experimental.sh [dock] [switch] [experimental]
# The report and screenshots are in $TMPDIR/dictify-dock-and-experimental/

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

choose_scenarios "dock switch experimental" "$@"
begin dock-and-experimental
build_tools shared/axui
if has_model parakeet-tdt-0.6b-v2; then give_model parakeet-tdt-0.6b-v2; fi

NAME="DictifyDockCheck"
DOMAIN="com.dictify.app.dockcheck"
COPY="$WORK/$NAME.app"
renamed_copy "$COPY" "$DOMAIN"
at_end remove_copy
remove_copy() { stop_app; forget_copy "$COPY" "$DOMAIN"; }
APP_NAME="$NAME"

ax() { "$TOOLS/axui" "$@" 2>/dev/null; }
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
    defaults write "$DOMAIN" debugDataDirectory -string "$DATA"
    while [ $# -gt 0 ]; do defaults write "$DOMAIN" "$1" -bool "$2"; shift 2; done
    # -F drops the saved window state. With it, macOS reports the launch as a
    # restore, and Dictify stays in the menu bar on those.
    open -F "$COPY"
    [ "$(settle 1 windows "$NAME")" = 1 ] || die "the app opened no window"
}

for scenario in $SCENARIOS; do
case "$scenario" in
dock)
echo "Show App in Dock: off"
start showInDock NO
expect "launch: no Dock icon" no "$(dock)"
close_window
ax menu "$NAME" "Open Dictify"
expect "Open Dictify in the menu bar: the window opens" 1 "$(settle 1 windows "$NAME")"
expect "  no Dock icon" no "$(dock)"
close_window
expect "  window closed: no Dock icon" no "$(dock)"
osascript -e 'tell application "Finder" to activate'
open "$COPY"
expect "app opened while it runs: the window opens" 1 "$(settle 1 windows "$NAME")"
expect "  in front of the other apps" "$NAME" "$(settle "$NAME" front)"
expect "  no Dock icon" no "$(dock)"
close_window
expect "  window closed: no Dock icon" no "$(dock)"
open "$COPY"; settle 1 windows "$NAME" >/dev/null
osascript -e 'tell application "Finder"
    activate
    make new Finder window
end tell' >/dev/null
settle Finder front >/dev/null
open "$COPY"
expect "app opened with its window behind Finder: comes to the front" "$NAME" "$(settle "$NAME" front)"
expect "  no Dock icon" no "$(dock)"
osascript -e 'tell application "Finder" to close front window' >/dev/null
;;
switch)
echo "Changing Show App in Dock in General"
start showInDock NO
ax select "$NAME" General; settle 0 switch "$NAME" "Show App in Dock" >/dev/null
ax press "$NAME" "Show App in Dock"
expect "switched on: Dock icon" yes "$(dock)"
PID=$(pid)
close_window
expect "  window closed: the icon stays" yes "$(dock)"
if [ "$(pid)" != "$PID" ]; then
    # Some utilities quit an app when its last window closes.
    by=$(/usr/bin/log show --last 1m --predicate "eventMessage CONTAINS \"$DOMAIN\" AND eventMessage CONTAINS[c] \"quitting\"" --style compact 2>/dev/null | grep -o 'Df [^[]*' | head -1)
    note "quit by another app on this Mac: ${by#Df }"
fi
expect "  still the same process" "$PID" "$(pid)"
open "$COPY"
expect "  app opened: the window opens" 1 "$(settle 1 windows "$NAME")"
expect "  Dock icon" yes "$(dock)"
ax select "$NAME" General; settle 1 switch "$NAME" "Show App in Dock" >/dev/null
ax press "$NAME" "Show App in Dock"
expect "switched off: no Dock icon" no "$(dock)"
;;
experimental)
echo "Enable Experimental Features"
start showInDock NO
expect "new user: the pages are hidden" 0 "$(await_pages 0)"
shot sidebar-off
ax select "$NAME" General
expect "  the switch is off" 0 "$(settle 0 switch "$NAME" "Enable Experimental Features")"
ax press "$NAME" "Enable Experimental Features"
expect "switched on: both pages show" 2 "$(await_pages 2)"
shot sidebar-on
ax press "$NAME" "Enable Experimental Features"
expect "switched off: both are hidden again" 0 "$(await_pages 0)"

for key in stickEnabled trainingDataCollectionEnabled; do
    # The stick is only looked for with Accessibility access, which the copy
    # does not have, so this asks for no Bluetooth permission.
    start showInDock NO "$key" YES
    expect "update with $key on: the pages stay" 2 "$(await_pages 2)"
done
start showInDock NO trainingDataCollectionEnabled YES experimentalFeaturesEnabled NO
expect "switched off earlier with training mode on: the pages stay hidden" 0 "$(await_pages 0)"
if has_model parakeet-tdt-0.6b-v2; then
    # Training mode loads the downloaded models; nothing else does here, as
    # the main model is Whisper.
    loads() { /usr/bin/log show --last 2m --info --predicate "processIdentifier == $(pid) AND eventMessage BEGINSWITH \"Speech model loaded\"" --style compact 2>/dev/null | grep -c "Speech model loaded"; }
    expect "  training mode does not run" 0 "$(loads)"
    ax select "$NAME" General; settle 0 switch "$NAME" "Enable Experimental Features" >/dev/null
    ax press "$NAME" "Enable Experimental Features"
    n=0; for _ in $(seq 1 30); do n=$(loads); [ "$n" -gt 0 ] && break; sleep 1; done
    expect "  switched on: training mode runs again" yes "$([ "$n" -gt 0 ] && echo yes || echo no)"
else
    skipped "training mode starts and stops" "no speech model in the Debug app"
fi
;;
esac
echo
done
finish
