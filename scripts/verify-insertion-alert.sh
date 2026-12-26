#!/bin/bash
# Verifies end to end that the "Dictation not inserted" alert does not hold
# Dictify up while it is on screen.
#
# A dictation into a password field is never inserted: Dictify parks it on
# the clipboard and shows an alert that says why. The checks:
#
#   1. the alert comes up                        (the scenario is real)
#   2. the dictation is in history at once       (not when the alert closes)
#   3. a second dictation records while it is up (Dictify is idle again)
#
# Needs: the Debug build, an unlocked screen, Parakeet V2 downloaded in the
# Debug app, and "Dictify Debug" allowed Microphone and Accessibility access.
#
# Usage: scripts/verify-insertion-alert.sh
# Output: $TMPDIR/dictify-insertion-alert/ - report.txt and the app's log.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

[ $# = 0 ] || die "this check is one story and takes no scenarios"
begin insertion-alert
give_model parakeet-tdt-0.6b-v2
take_over
borrow_clipboard     # the dictation is parked there

dismiss_alerts() {
    osascript >/dev/null 2>&1 <<'OSA'
tell application "System Events"
    if exists process "Dictify Debug" then
        tell process "Dictify Debug"
            repeat 5 times
                set found to false
                repeat with w in windows
                    if exists button "OK" of w then
                        click button "OK" of w
                        set found to true
                    end if
                end repeat
                if not found then exit repeat
                delay 0.3
            end repeat
        end tell
    end if
end tell
OSA
}

at_end dismiss_alerts

alert_up() {
    osascript 2>/dev/null <<'OSA' | grep -q "Dictation not inserted"
tell application "System Events"
    tell process "Dictify Debug"
        set out to ""
        repeat with w in windows
            try
                set out to out & (value of static texts of w as text) & " "
            end try
        end repeat
        return out
    end tell
end tell
OSA
}

start_app
before=$(history_ids)
open_field secure
dictate "Please keep this dictation out of the password field"
wait_for_log "$MARK" "Skipped clipboard paste into secure/protected field" 30 \
    || { trace; die "the dictation never reached the secure-field check"; }
sleep 2
ok "1. the alert came up" alert_up
read_history "$before"
ok "2. the dictation is in History while the alert is up" contains "$REFINED" dictation
note "History: ${REFINED:-nothing}"

# The alert has the focus now. The click still goes to the password field.
uncovered
TARGET=$(frontmost)
note "in front before the second dictation: $TARGET"
dictate "This is the second dictation"
note "alert still up after the second dictation: $(alert_up && echo yes || echo no)"
recorded=0; wait_for_log "$MARK" "Captured [0-9]+ bytes" 15 && recorded=1
check "3. a second dictation recorded while the alert was up" "$recorded"
[ "$recorded" = 1 ] || { screencapture -x "$WORK/failure.png"; note "screenshot: $WORK/failure.png"; }
trace
echo
finish
