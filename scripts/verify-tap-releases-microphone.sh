#!/bin/bash
# Verifies end to end that a tap on the activation key lets go of the
# microphone, and that the key works afterwards.
#
# A tap starts a recording and cancels it at once. Letting go of the microphone
# makes macOS report a change of the audio configuration, and Dictify answered
# that by starting the microphone again, after the cancel. It stayed on with
# nothing to show for it, and the next press ended the app: "required condition
# is false: nullptr == Tap()".
#
# The Debug-only `debugMicrophoneStopDelay` holds the stop open for 0.4 s, so
# that the report comes in the middle of it, which otherwise takes luck: with
# it, the old code ended in 6 of 6 rounds. macOS reports a change most often on
# the first press after a launch, so there are ROUNDS of them (6): start the
# app, tap, look at the microphone, tap again. The last round ends with a
# dictation.
#
# The ways this test could go wrong: the taps are not seen (counted), the
# microphone is on because of another app (only Dictify's own use is read), the
# app has ended and so uses no microphone (checked), a press shorter than a
# person can make, whose release is lost (0.06 to 0.13 s here).
#
# Needs: what scripts/lib/e2e.sh needs. Leave the Mac alone for the minute.
#
# Usage: scripts/verify-tap-releases-microphone.sh
# Output: $TMPDIR/dictify-tap-releases-microphone/ - report.txt and the app's log

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

ROUNDS="${ROUNDS:-6}"

begin tap-releases-microphone
build_tools onboarding/micuse
give_model parakeet-tdt-0.6b-v2
take_over
uses_microphone() { [ "$("$TOOLS/micuse" "$APP_NAME")" = yes ]; }
alive() { kill -0 "$APP_PID" 2>/dev/null; }

seen=0 changes=0 restarts=0 left_on=0 ended=0
for (( i=1; i<=ROUNDS; i++ )); do
    start_app -debugMicrophoneStopDelay '<real>0.4</real>'
    open_field
    MARK=$(log_mark)
    for length in "0.$(printf '%02d' $((i + 5)))" 0.1; do
        uncovered
        # shellcheck disable=SC2086
        "$TOOLS/trigger" "$length" $FIELD_POINT
        sleep 1.3    # longer than the stop and the recovery take
        alive || { note "round $i: the app ended"; ended=$((ended + 1)); break; }
        uses_microphone && { note "round $i: the microphone is still on"; left_on=$((left_on + 1)); }
    done
    seen=$((seen + $(log_since "$MARK" | grep -c "Trigger pressed")))
    changes=$((changes + $(log_since "$MARK" | grep -c "configuration change")))
    restarts=$((restarts + $(log_since "$MARK" | grep -c "Recovered capture")))
done
note "Dictify answered $changes change(s) of the audio in $ROUNDS rounds"
expect "every tap was seen (the scenario is real)" "$((ROUNDS * 2))" "$seen"
expect "the app never ended" 0 "$ended"
expect "the microphone was off after every tap" 0 "$left_on"
expect "nothing was started again after a cancel" 0 "$restarts"
if alive; then
    dictate "The quarterly report is ready for review"
    wait_for_end 20
    ok "the next dictation lands" contains "$(field_text)" "quarterly"
else
    check "the next dictation lands" 0
fi
finish
