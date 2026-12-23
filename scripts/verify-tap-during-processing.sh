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
# Needs: the Debug build, an unlocked screen, a microphone and speakers, a
# Parakeet model chosen and installed in the com.dictify.app.debug domain, and
# "Dictify Debug" allowed Microphone and Accessibility access. Scenario 2
# refines with Groq when the Debug domain has an API key; without one the
# transcript itself is inserted, which the checks accept.
#
# Usage: scripts/verify-tap-during-processing.sh [scenario numbers...]
#        DICTIFY_APP=/path/to/Dictify\ Debug.app scripts/verify-tap-during-processing.sh
# Output: $TMPDIR/dictify-tap-during-processing/report.txt, the app's log and
# screenshots.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APP="${DICTIFY_APP:-$PWD/build-debug/Build/Products/Debug/Dictify Debug.app}"
WORK="${TMPDIR:-/tmp}/dictify-tap-during-processing"
HISTORY="$HOME/Library/Application Support/Dictify-Debug/history.json"
# Parakeet keeps the fillers and refinement drops them, so the two texts differ.
SENTENCE="Um, the quarterly report is ready, and uh, the team can read it before Thursday"
KEYWORD="quarterly"
HOLD=7                  # seconds; longer than `say` needs for SENTENCE
FIELD_POINT="270 172"   # see fixtures/silent-microphone/textfield.swift
SCENARIOS="${*:-1 2 3 4}"

pass=0 fail=0
check()  { if [ "$2" = 1 ]; then printf '  PASS  %s\n' "$1"; pass=$((pass+1));
           else printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); fi; }
note()   { printf '        %s\n' "$1"; }
die()    { printf 'ABORT: %b\n' "$1" >&2; exit 2; }

# ---------------------------------------------------------------- preflight

[ -d "$APP" ] || die "no Debug build at $APP - run: xcodebuild -project Dictify.xcodeproj -scheme Dictify -configuration Debug -derivedDataPath build-debug ENABLE_DEBUG_DYLIB=NO build"
if ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | grep -q true; then
    die "the screen is locked"
fi
[ "$(defaults read com.dictify.app.debug middleMouseEnabled 2>/dev/null)" != "0" ] \
    || die "middleMouseEnabled is off in the Debug domain - the harness triggers dictations with a middle click"
case "$(defaults read com.dictify.app.debug transcriptionProvider 2>/dev/null)" in
    parakeet*) ;;
    *) die "choose a Parakeet model in the Debug build first" ;;
esac

rm -rf "$WORK"; mkdir -p "$WORK" || die "cannot make $WORK"
exec > >(tee "$WORK/report.txt") 2>&1

for tool in clipboard-parking/trigger clipboard-parking/axfield insertion-alert/windowat silent-microphone/textfield; do
    xcrun swiftc -O "scripts/fixtures/$tool.swift" -o "$WORK/$(basename "$tool")" 2>>"$WORK/build.txt" \
        || { cat "$WORK/build.txt"; die "could not build the fixture $tool"; }
done

# The installed app answers the same middle click. Put it back at the end.
RELAUNCH=0
if pgrep -f "/Applications/Dictify.app" >/dev/null; then
    osascript -e 'tell application "Dictify" to quit' >/dev/null 2>&1
    sleep 2
    RELAUNCH=1
fi
pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1; sleep 1

VOLUME_WAS=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null)
osascript -e 'set volume output volume 55' >/dev/null 2>&1

/usr/bin/log stream --level default --style compact \
    --predicate 'subsystem == "com.dictify.app" AND process == "Dictify Debug"' >"$WORK/app.log" 2>/dev/null &
STREAM_PID=$!

cleanup() {
    [ -n "${FIELD_PID:-}" ] && { kill "$FIELD_PID"; wait "$FIELD_PID"; } >/dev/null 2>&1
    [ -n "${APP_PID:-}" ] && { kill "$APP_PID"; wait "$APP_PID"; } >/dev/null 2>&1
    { kill "$STREAM_PID"; wait "$STREAM_PID"; } >/dev/null 2>&1
    [ -n "$VOLUME_WAS" ] && osascript -e "set volume output volume $VOLUME_WAS" >/dev/null 2>&1
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1
    pkill -x textfield >/dev/null 2>&1
    [ "$RELAUNCH" = 1 ] && open -a /Applications/Dictify.app >/dev/null 2>&1
}
trap cleanup EXIT

# ------------------------------------------------------------------ helpers

log_lines() { tail -c +"$(( $1 + 1 ))" "$WORK/app.log"; }   # $1 = byte offset
log_mark()  { stat -f %z "$WORK/app.log"; }

wait_for_log() {  # $1 = offset, $2 = regex, $3 = seconds
    local waited=0
    while [ "$waited" -lt $(( $3 * 10 )) ]; do
        log_lines "$1" | grep -qE "$2" && return 0
        sleep 0.1
        waited=$((waited+1))
    done
    return 1
}

# Launched straight, not through open(1), which can start a stale bundle. The
# values are property lists: a bare NO would arrive as a string.
start_app() {
    [ -n "${APP_PID:-}" ] && { kill "$APP_PID" >/dev/null 2>&1; wait "$APP_PID" 2>/dev/null; }
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1; sleep 1
    local mark; mark=$(log_mark)
    "$APP/Contents/MacOS/Dictify Debug" -stickEnabled '<false/>' \
        -trainingDataCollectionEnabled '<false/>' "$@" >>"$WORK/app.out" 2>&1 &
    APP_PID=$!
    wait_for_log "$mark" "Key monitors registered" 15 \
        || die "the Debug build did not start its key monitors - give \"Dictify Debug\" Microphone and Accessibility access"
    wait_for_log "$mark" "Speech model loaded" 20 || die "the speech model did not load"
    sleep 1
}

frontmost() { osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null; }

# A fresh, empty, focused text field in front.
open_field() {
    [ -n "${FIELD_PID:-}" ] && { kill "$FIELD_PID"; wait "$FIELD_PID"; } >/dev/null 2>&1
    pkill -x textfield >/dev/null 2>&1
    "$WORK/textfield" >/dev/null 2>&1 &
    FIELD_PID=$!
    # Dictify inserts into the frontmost app: if the field is not in front,
    # the dictation would land in whatever the user is working in.
    local tries=0 under=""
    while [ "$tries" -lt 20 ]; do
        sleep 0.5
        # shellcheck disable=SC2086 # "x y" splits into two arguments on purpose
        under=$("$WORK/windowat" $FIELD_POINT)
        case "$under" in textfield*) [ "$(frontmost)" = "textfield" ] && return 0 ;; esac
        tries=$((tries+1))
    done
    screencapture -x "$WORK/blocked.png"
    die "the text field fixture is not usable (front: $(frontmost), click point: $under) - leave the Mac alone while the run is going, see $WORK/blocked.png"
}

field_text() { "$WORK/axfield" | sed -n 's/.* text=//p'; }

# Holds the trigger while `say` speaks the sentence, then taps it for $1
# seconds if given. Sets MARK, the log offset at the start.
speak() {
    MARK=$(log_mark)
    # shellcheck disable=SC2086
    "$WORK/trigger" "$HOLD" $FIELD_POINT ${1:-} &
    local trigger_pid=$!
    sleep 0.9
    say -r 180 "$SENTENCE"
    wait "$trigger_pid"
}

# A press under the 0.2 s tap/hold threshold.
# shellcheck disable=SC2086
tap() { "$WORK/trigger" 0.12 $FIELD_POINT; }

# Waits for the dictation to land, or to end some other way.
wait_for_end() {
    wait_for_log "$MARK" "insert landed|Clipboard paste (landed|unknown|missed)|cancelled by user|error state" "${1:-20}" \
        || note "the dictation did not end within ${1:-20} s"
    sleep 2
}

# The ids in History, to tell new entries from old ones at the 500 entry cap.
history_ids() { python3 -I -c 'import json,sys; print(" ".join(r["id"] for r in json.load(open(sys.argv[1]))))' "$HISTORY" 2>/dev/null; }

# Prints "count<US>raw<US>refined" of the entries added since the snapshot $1.
history_new() {
    python3 -I -c '
import json, sys
old = set(sys.argv[2].split())
new = [r for r in json.load(open(sys.argv[1])) if r["id"] not in old]
first = new[0] if new else {}
print("\x1f".join([str(len(new)), first.get("rawText", ""), first.get("refinedText", "")]))' "$HISTORY" "$1" 2>/dev/null \
        || printf '0\x1f\x1f\n'
}

read_history() { IFS=$'\x1f' read -r NEW RAW REFINED < <(history_new "$1"); }

show_trace() {
    log_lines "$MARK" | grep -E "Trigger pressed|Recorded|Transcri|Refinement|Tap ignored|cancelled|error state|insert landed|Clipboard paste" \
        | sed -E 's/^[0-9-]+ ([0-9:.]+)[^]]*\] /\1 /' | head -16 | sed 's/^/        /'
}

has_keyword() { echo "$1" | grep -qi "$KEYWORD"; }
bool() { if "$@"; then echo 1; else echo 0; fi; }

echo "A finished dictation survives a tap and a crash, end to end"
echo "App: $APP"
echo

for scenario in $SCENARIOS; do
case "$scenario" in
1)
    echo "1. A tap while the dictation is transcribed"
    start_app -refinementEnabled '<false/>'
    open_field
    before=$(history_ids)
    speak 0.03    # transcribing takes about 0.1 s: the tap must end before it
    wait_for_end
    show_trace
    text=$(field_text); read_history "$before"
    note "inserted: ${text:-nothing}"
    # A tap is handled on release, which logs one of the first two lines.
    first=$(log_lines "$MARK" | grep -oE "Tap ignored|cancelled by user|Transcribed with" | head -1)
    check "1a. the tap ended before the transcript came (the scenario is real)" \
        "$([ -n "$first" ] && [ "$first" != "Transcribed with" ] && echo 1 || echo 0)"
    check "1b. the dictation landed in the field" "$(bool has_keyword "$text")"
    check "1c. History has it, once" "$([ "$NEW" = 1 ] && has_keyword "$RAW" && echo 1 || echo 0)"
    ;;
2)
    echo "2. Three taps while the dictation is refined"
    start_app -refinementEnabled '<true/>' -debugRefinementDelay '<real>3</real>'
    open_field
    before=$(history_ids)
    speak
    wait_for_log "$MARK" "Transcribed with" 15 || note "never transcribed"
    sleep 0.3
    tap; sleep 0.4; tap; sleep 0.4; tap
    sleep 0.3
    screencapture -x "$WORK/after-taps.png"
    read_history "$before"
    check "2a. History already has the words while Dictify refines" \
        "$([ "$NEW" = 1 ] && has_keyword "$RAW" && has_keyword "$REFINED" && echo 1 || echo 0)"
    wait_for_end 30
    show_trace
    text=$(field_text); read_history "$before"
    note "inserted: ${text:-nothing}"
    note "transcript: ${RAW:-nothing}"
    note "History:  ${REFINED:-nothing}"
    note "screenshot after the taps: $WORK/after-taps.png"
    check "2b. the dictation landed in the field, once" \
        "$([ "$(echo "$text" | grep -oi "$KEYWORD" | wc -l | tr -d ' ')" = 1 ] && echo 1 || echo 0)"
    check "2c. History has one entry, with the inserted text" \
        "$([ "$NEW" = 1 ] && [ -n "$text" ] && [ "$REFINED" = "$text" ] && echo 1 || echo 0)"
    ;;
3)
    echo "3. The app is killed while it refines"
    start_app -refinementEnabled '<true/>' -debugRefinementDelay '<real>8</real>'
    open_field
    before=$(history_ids)
    speak
    wait_for_log "$MARK" "Transcribed with" 15 || note "never transcribed"
    sleep 1
    kill -9 "$APP_PID"; wait "$APP_PID" 2>/dev/null
    show_trace
    check "3a. nothing was inserted (the scenario is real)" "$([ -z "$(field_text)" ] && echo 1 || echo 0)"
    start_app -refinementEnabled '<false/>'
    read_history "$before"
    note "History:  ${REFINED:-nothing}"
    check "3b. History has the words after a relaunch" \
        "$([ "$NEW" = 1 ] && has_keyword "$REFINED" && echo 1 || echo 0)"
    ;;
4)
    echo "4. A tap with nothing in progress"
    start_app -refinementEnabled '<false/>'
    open_field
    before=$(history_ids)
    MARK=$(log_mark)
    tap
    sleep 2
    show_trace
    read_history "$before"
    check "4a. the tap recorded nothing" \
        "$(log_lines "$MARK" | grep -qE "Captured [0-9]+ bytes|error state" && echo 0 || echo 1)"
    check "4b. nothing was inserted or added to History" "$([ -z "$(field_text)" ] && [ "$NEW" = 0 ] && echo 1 || echo 0)"
    speak
    wait_for_end
    show_trace
    text=$(field_text); read_history "$before"
    note "inserted: ${text:-nothing}"
    check "4c. the next dictation landed and is in History, once" \
        "$(has_keyword "$text" && [ "$NEW" = 1 ] && echo 1 || echo 0)"
    ;;
*) die "unknown scenario $scenario" ;;
esac
echo
done

if [ "$fail" -eq 0 ]; then
    echo "PASS - $pass checks"
else
    echo "FAIL - $fail of $((pass + fail)) checks failed"
fi
echo "Report: $WORK/report.txt"
exit "$fail"
