#!/bin/bash
# Verifies end to end that a finished dictation is never lost while Dictify
# works on it.
#
# A tap on the activation key (shorter than the tap/hold threshold) discards
# the recording it started. It used to discard the previous dictation too if
# that one was still being transcribed or refined: a 67 second dictation was
# lost to an accidental tap. History was only written after insertion, so not
# even the transcript was left.
#
# The scenarios, each a real dictation spoken with `say`:
#
#   1. a tap while the dictation is transcribed - it still lands
#   2. three taps while the dictation is refined (the reported case) - it still
#      lands, once, and History holds the text that was inserted
#   3. the app is killed while it refines - History has the words after a
#      relaunch
#   4. a tap with nothing in progress - still discards its own recording, and
#      the next dictation works
#
# The refining stage is held open with the Debug-only `debugRefinementDelay`
# launch argument, so scenarios 2 and 3 always act inside it.
#
# Needs: the Debug build, an unlocked screen, Parakeet V2 downloaded in the
# Debug app, and "Dictify Debug" allowed Microphone and Accessibility access.
# Scenario 2 refines with Groq when the Debug app has an API key; without one
# the transcript itself is inserted, which the checks accept.
#
# Usage: scripts/verify-tap-during-processing.sh [1] [2] [3] [4]
# Output: $TMPDIR/dictify-tap-during-processing/ - report.txt, the app's log and
# a screenshot.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

# Parakeet keeps the fillers and refinement drops them, so the two texts differ.
SENTENCE="Um, the quarterly report is ready, and uh, the team can read it before Thursday"
KEYWORD="quarterly"

choose_scenarios "1 2 3 4" "$@"
begin tap-during-processing
give_model parakeet-tdt-0.6b-v2
take_over

# A press under the 0.2 s tap/hold threshold.
# shellcheck disable=SC2086
tap() { "$TOOLS/trigger" 0.12 $FIELD_POINT; }
# History has one new entry, and its transcript has the words.
saved_once() { [ "$NEW" = 1 ] && contains "$RAW" "$KEYWORD"; }

for scenario in $SCENARIOS; do
case "$scenario" in
1)
    echo "1. A tap while the dictation is transcribed"
    start_app
    open_field
    before=$(history_ids)
    dictate "$SENTENCE" "" 0.03    # transcribing takes about 0.1 s: the tap must end before it
    wait_for_end
    trace
    text=$(field_text); read_history "$before"
    note "inserted: ${text:-nothing}"
    # A tap is handled on release, which logs one of the first two lines.
    first=$(log_since "$MARK" | grep -oE "Tap ignored|cancelled by user|Transcribed with" | head -1)
    ok "1a. the tap ended before the transcript came (the scenario is real)" contains "$first" "Tap ignored\|cancelled by user"
    ok "1b. the dictation landed in the field" contains "$text" "$KEYWORD"
    ok "1c. History has it, once" saved_once
    ;;
2)
    echo "2. Three taps while the dictation is refined"
    start_app -refinementEnabled '<true/>' -debugRefinementDelay '<real>3</real>'
    open_field
    before=$(history_ids)
    dictate "$SENTENCE"
    wait_for_log "$MARK" "Transcribed with" 15 || note "never transcribed"
    sleep 0.3
    tap; sleep 0.4; tap; sleep 0.4; tap
    sleep 0.3
    screencapture -x "$WORK/after-taps.png"
    read_history "$before"
    ok "2a. History already has the words while Dictify refines" saved_once
    wait_for_end
    trace
    text=$(field_text); read_history "$before"
    note "inserted: ${text:-nothing}"
    note "transcript: ${RAW:-nothing}"
    note "History:  ${REFINED:-nothing}"
    note "screenshot after the taps: $WORK/after-taps.png"
    expect "2b. the dictation landed in the field, once" 1 "$(echo "$text" | grep -oi "$KEYWORD" | grep -c .)"
    expect "2c. History has one entry" 1 "$NEW"
    expect "2d. History has the inserted text" "${text:-some text}" "$REFINED"
    ;;
3)
    echo "3. The app is killed while it refines"
    start_app -refinementEnabled '<true/>' -debugRefinementDelay '<real>8</real>'
    open_field
    before=$(history_ids)
    dictate "$SENTENCE"
    wait_for_log "$MARK" "Transcribed with" 15 || note "never transcribed"
    sleep 1
    kill -9 "$APP_PID"
    trace
    ok "3a. nothing was inserted (the scenario is real)" [ -z "$(field_text)" ]
    start_app
    read_history "$before"
    note "History:  ${REFINED:-nothing}"
    ok "3b. History has the words after a relaunch" saved_once
    ;;
4)
    echo "4. A tap with nothing in progress"
    start_app
    open_field
    before=$(history_ids)
    MARK=$(log_mark)
    tap
    sleep 2
    trace
    read_history "$before"
    ok "4a. the tap recorded nothing" not logged "Captured [0-9]+ bytes|error state"
    ok "4b. nothing was inserted" [ -z "$(field_text)" ]
    expect "4c. nothing was added to History" 0 "$NEW"
    dictate "$SENTENCE"
    wait_for_end
    trace
    text=$(field_text); read_history "$before"
    note "inserted: ${text:-nothing}"
    ok "4d. the next dictation landed" contains "$text" "$KEYWORD"
    ok "4e. and is in History, once" saved_once
    ;;
esac
echo
done
finish
