#!/bin/bash
# Verifies end to end that Dictify never records silence without saying so,
# that it does not use the MacBook microphone while the lid is closed, and that
# a microphone chosen by name is never swapped for another one.
#
# In clamshell mode macOS keeps the MacBook microphone as an input device, and
# often as the default one, but the hardware cuts it off: it delivers digital
# silence. Dictify used to record that silence, get no text back and go idle
# without a word, so the dictation looked like it worked.
#
# The scenarios, each a real dictation spoken with `say`:
#
#   1. a source that delivers digital silence (the Microsoft Teams loopback,
#      silent while no call runs) - the user sees an error, nothing lands
#   2. lid closed, "System Default" is the MacBook microphone (the reported
#      case) - Dictify records from another microphone or says why it cannot
#   3. lid closed, the MacBook microphone chosen by name - the user is told
#      there is no sound; no other microphone records in its place
#   4. lid open, the MacBook microphone chosen by name - the dictation lands
#      (the fix must not lose the built-in microphone). With the lid really
#      closed this fails at 4b: the hardware delivers silence
#   5. lid closed, a USB microphone that is not the macOS default chosen by
#      name - Dictify records from exactly that one. Skipped without such a
#      microphone. The text is not checked: it may not hear the speakers
#   6. the lid closes while the user speaks into the MacBook microphone - the
#      words spoken before that still land
#   7. the same, and the key is let go before Dictify has dealt with it
#
# Scenarios 6 and 7 need a voice whatever the real lid does, so a test
# microphone around the Teams loopback plays the MacBook one (Debug-only
# `debugBuiltInMicrophoneUID`). `say` speaks into the loopback. The lid state
# is in the Debug domain for that time, because it has to change under way.
#
# The lid state of scenarios 2 and 3 is simulated with the Debug-only
# `debugLidClosed` launch argument; a real clamshell test needs an external
# display and is done by hand.
#
# Needs: the Debug build, an unlocked screen, the MacBook microphone and
# speakers, the Microsoft Teams audio device, Parakeet V2 downloaded in the
# Debug app, and "Dictify Debug" allowed Microphone and Accessibility access.
#
# Usage: scripts/verify-silent-microphone.sh [1] [2] [3] [4] [5] [6] [7]
# Output: $TMPDIR/dictify-silent-microphone/ - report.txt, the app's log and a
# screenshot of each scenario's indicator.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

SILENT_UID="MSLoopbackDriverDevice_UID"
LOOPBACK="Microsoft Teams Audio"
BUILTIN_UID="BuiltInMicrophoneDevice"
TEST_UID="dictify.test.microphone"
SENTENCE="The quarterly report is ready for review"
KEYWORD="quarterly"

choose_scenarios "1 2 3 4 5 6 7" "$@"
begin silent-microphone
build_tools shared/tempmic silent-microphone/inputdevices
give_model parakeet-tdt-0.6b-v2
take_over
use_speakers     # the microphones are the subject here, so no virtual one
TEMPMIC_PID=""
at_end 'stop "$TEMPMIC_PID"; defaults delete "$DOMAIN" debugLidClosed >/dev/null 2>&1'

# One dictation, with a screenshot of how it ends. With $2, the lid closes after
# the words, and the key stays down that many seconds more.
record() {  # $1 = name for the screenshots, $2 = seconds from the lid to the key
    SHOT="$WORK/$1.png"
    local from; from=$(log_mark)
    # An error is on screen for three seconds only: photograph it as it comes.
    ( wait_for_log "$from" "Pipeline entered error state" 25 && sleep 0.4 \
        && screencapture -x "$WORK/$1-error.png" ) &
    if [ -n "${2:-}" ]; then HOLD_AFTER="$2" hold_while "$FIELD_POINT" "" speak_and_close_lid
    else dictate "$SENTENCE"; fi
    if ! wait_for_end 20; then
        # A stall: keep the app's stacks to find out where.
        sample "$APP_PID" 3 -file "$WORK/stall-$1.txt" >/dev/null 2>&1
        note "stacks: $WORK/stall-$1.txt"
    fi
    screencapture -x "$SHOT"
    sleep 1.5
    trace "Trigger|configuration change|interrupted|Recorded|Input device|Engine started|Captured|silent|Transcri|error state|insert landed|Clipboard paste|Failed to start"
    note "screenshot: $SHOT"
    [ -f "${SHOT%.png}-error.png" ] && note "error on screen: ${SHOT%.png}-error.png"
}

# Closes the simulated lid when the words are out, and changes the microphone as
# the hardware would.
speak_and_close_lid() {
    speak "$SENTENCE"
    sleep 0.3
    defaults write "$DOMAIN" debugLidClosed -bool true
    kill -USR1 "$TEMPMIC_PID"
}

device_line() { log_since "$MARK" | grep -m1 "Input device:" | sed 's/.*Input device: //'; }
errored()     { log_since "$MARK" | grep -m1 "Pipeline entered error state" | sed 's/.*error state: //'; }

for scenario in $SCENARIOS; do
case "$scenario" in
1)
    echo "1. A source that delivers digital silence"
    start_app -selectedInputDeviceUID "$SILENT_UID"
    open_field
    record silent-source
    ok "1a. the capture was digital silence (the scenario is real)" logged "Captured [0-9]+ bytes.*peak 0(\.0+)?,"
    err=$(errored)
    note "error shown: ${err:-none}"
    ok "1b. the user is told there was no sound" contains "$err" "no sound"
    ok "1c. nothing was inserted" [ -z "$(field_text)" ]
    ;;
2)
    echo "2. Lid closed, System Default is the MacBook microphone"
    default=$("$TOOLS/inputdevices" | awk -F'\t' '$4 == "default" { print $2 " (" $1 ")" }')
    note "macOS default input: ${default:-none}"
    case "$default" in
        *"($BUILTIN_UID)") ;;
        *) note "the default is not the MacBook microphone, so this run does not cover the stand-in" ;;
    esac
    start_app -selectedInputDeviceUID "" -debugLidClosed '<true/>'
    open_field
    record lid-closed-default
    dev=$(device_line)
    err=$(errored)
    text=$(field_text)
    note "device used: ${dev:-none logged}"
    note "error shown: ${err:-none}"
    note "inserted: ${text:-nothing}"
    if [ -n "$dev" ] && ! echo "$dev" | grep -q "($BUILTIN_UID)"; then off=1
    elif [ -z "$dev" ] && echo "$err" | grep -qi "no sound"; then off=1
    else off=0; fi
    check "2a. Dictify did not record from the MacBook microphone" "$off"
    ok "2b. the dictation landed or the user was told why not" [ -n "$text$err" ]
    ;;
3)
    echo "3. Lid closed, the MacBook microphone chosen by name"
    start_app -selectedInputDeviceUID "$BUILTIN_UID" -debugLidClosed '<true/>'
    open_field
    record lid-closed-chosen
    dev=$(device_line)
    err=$(errored)
    text=$(field_text)
    note "device used: ${dev:-none}"
    note "error shown: ${err:-none}"
    note "inserted: ${text:-nothing}"
    ok "3a. no other microphone recorded in its place" [ -z "$dev" ]
    ok "3b. the user is told there is no sound from the microphone" contains "$err" "no sound"
    ok "3c. nothing was inserted" [ -z "$text$(log_line "insert landed")" ]
    ;;
4)
    echo "4. Lid open, the MacBook microphone chosen by name"
    start_app -selectedInputDeviceUID "$BUILTIN_UID" -debugLidClosed '<false/>'
    open_field
    record lid-open
    dev=$(device_line)
    text=$(field_text)
    note "device used: ${dev:-none logged}"
    note "inserted: ${text:-nothing}"
    ok "4a. Dictify recorded from the MacBook microphone" contains "$dev" "($BUILTIN_UID)"
    ok "4b. the dictation landed in the field" contains "$text" "$KEYWORD"
    ;;
5)
    echo "5. Lid closed, a microphone that is not the macOS default chosen by name"
    other=$("$TOOLS/inputdevices" | awk -F'\t' '$3 == "usb" && $4 != "default" { print; exit }')
    if [ -z "$other" ]; then
        skipped "5a. Dictify recorded from the chosen microphone" "no USB microphone besides the default one"
    else
        uid=$(printf '%s' "$other" | cut -f1)
        note "chosen: $(printf '%s' "$other" | cut -f2) ($uid)"
        start_app -selectedInputDeviceUID "$uid" -debugLidClosed '<true/>'
        open_field
        record lid-closed-other
        dev=$(device_line)
        text=$(field_text)
        note "device used: ${dev:-none logged}"
        note "inserted: ${text:-nothing}"
        ok "5a. Dictify recorded from the chosen microphone" grep -qF "($uid)" <<<"$dev"
    fi
    ;;
6|7)
    if [ "$scenario" = 6 ]; then
        echo "6. The lid closes during a dictation, with the key still down"
        key_after=1
    else
        echo "7. The lid closes during a dictation, just before the key is let go"
        key_after=0.15
    fi
    "$TOOLS/tempmic" "$TEST_UID" "$SILENT_UID" "$BUILTIN_UID" >"$WORK/tempmic.txt" & TEMPMIC_PID=$!; disown "$TEMPMIC_PID"
    sleep 1.5
    defaults write "$DOMAIN" debugLidClosed -bool false
    start_app -selectedInputDeviceUID "$TEST_UID" -debugBuiltInMicrophoneUID "$TEST_UID"
    open_field
    VOICE_DEVICE="$LOOPBACK"
    record "lid-closes-$scenario" "$key_after"
    VOICE_DEVICE=""
    text=$(field_text)
    err=$(errored)
    note "error shown: ${err:-none}"
    note "inserted: ${text:-nothing}"
    # By time and not by the notice in the log: a key let go before macOS sends
    # the notice ends the capture, and Dictify no longer waits for it.
    changed=$(sed -n 's/^changed //p' "$WORK/tempmic.txt")
    ended=$(log_since "$MARK" | grep -m1 -E "Recorded|Audio capture interrupted" | awk '{ print $2 }')
    note "microphone changed at ${changed:-never}, recording ended at ${ended:-never}"
    [ -n "$changed" ] && [ -n "$ended" ] && [[ "$changed" < "$ended" ]] && real=1 || real=0
    check "${scenario}a. the microphone changed before the recording ended (the scenario is real)" "$real"
    ok "${scenario}b. the words spoken before that landed in the field" contains "$text" "$KEYWORD"
    ok "${scenario}c. no error was shown" [ -z "$err" ]
    stop "$TEMPMIC_PID"; TEMPMIC_PID=""
    defaults delete "$DOMAIN" debugLidClosed
    ;;
esac
echo
done

finish
