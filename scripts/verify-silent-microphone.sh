#!/bin/bash
# Verifies end to end that Dictify never records silence without saying so,
# and that it does not use the MacBook microphone while the lid is closed.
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
#   3. lid closed, the MacBook microphone chosen by name - the same
#   4. lid open, the MacBook microphone chosen by name - the dictation lands
#      (the fix must not lose the built-in microphone)
#
# The lid state of scenarios 2 and 3 is simulated with the Debug-only
# `debugLidClosed` launch argument; a real clamshell test needs an external
# display and is done by hand.
#
# Needs: the Debug build, an unlocked screen, the MacBook microphone and
# speakers, and a Parakeet model chosen and installed in the
# com.dictify.app.debug domain (the run makes no network request).
#
# Usage: scripts/verify-silent-microphone.sh [scenario numbers...]
#        DICTIFY_APP=/path/to/Dictify\ Debug.app scripts/verify-silent-microphone.sh
# Output: $TMPDIR/dictify-silent-microphone/report.txt and a screenshot of
# each scenario's indicator.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APP="${DICTIFY_APP:-$PWD/build-debug/Build/Products/Debug/Dictify Debug.app}"
WORK="${TMPDIR:-/tmp}/dictify-silent-microphone"
SILENT_UID="MSLoopbackDriverDevice_UID"
BUILTIN_UID="BuiltInMicrophoneDevice"
SENTENCE="The quarterly report is ready for review"
KEYWORD="quarterly"
FIELD_POINT="270 172"   # see fixtures/silent-microphone/textfield.swift
SCENARIOS="${*:-1 2 3 4}"

pass=0 fail=0
check()  { if [ "$2" = 1 ]; then printf '  PASS  %s\n' "$1"; pass=$((pass+1));
           else printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); fi; }
note()   { printf '        %s\n' "$1"; }
die()    { printf 'ABORT: %b\n' "$1" >&2; exit 2; }

# ---------------------------------------------------------------- preflight

[ -d "$APP" ] || die "no Debug build at $APP - run: xcodebuild -project Dictify.xcodeproj -scheme Dictify -configuration Debug -derivedDataPath build-debug CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO build"
if ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | grep -q true; then
    die "the screen is locked"
fi
[ "$(defaults read com.dictify.app.debug middleMouseEnabled 2>/dev/null)" != "0" ] \
    || die "middleMouseEnabled is off in the Debug domain - the harness triggers dictations with a middle click"
case "$(defaults read com.dictify.app.debug transcriptionProvider 2>/dev/null)" in
    parakeet*) ;;
    *) die "choose a Parakeet model in the Debug build first - the run makes no network request" ;;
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

# One log stream for the whole run: `log show` is too slow to catch the
# indicator's error, which is up for three seconds.
/usr/bin/log stream --level default --style compact \
    --predicate 'subsystem == "com.dictify.app" AND process == "Dictify Debug"' >"$WORK/app.log" 2>/dev/null &
STREAM_PID=$!

cleanup() {
    [ -n "${FIELD_PID:-}" ] && kill "$FIELD_PID" >/dev/null 2>&1
    [ -n "${APP_PID:-}" ] && kill "$APP_PID" >/dev/null 2>&1
    kill "$STREAM_PID" >/dev/null 2>&1
    [ -n "$VOLUME_WAS" ] && osascript -e "set volume output volume $VOLUME_WAS" >/dev/null 2>&1
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1
    pkill -x textfield >/dev/null 2>&1
    [ "$RELAUNCH" = 1 ] && open -a /Applications/Dictify.app >/dev/null 2>&1
}
trap cleanup EXIT

log_lines() { tail -c +"$(( $1 + 1 ))" "$WORK/app.log"; }   # $1 = byte offset
log_mark()  { stat -f %z "$WORK/app.log"; }

wait_for_log() {  # $1 = offset, $2 = regex, $3 = seconds
    local waited=0
    while [ "$waited" -lt $(( $3 * 4 )) ]; do
        log_lines "$1" | grep -qE "$2" && return 0
        sleep 0.25
        waited=$((waited+1))
    done
    return 1
}

# Starts the Debug app with the given extra launch arguments. Launched
# straight, not through open(1), which can start a stale bundle. Stick,
# refinement and training mode are off for this process only: none of them
# matter here, and with them off the run needs no network and no API key.
# The values are property lists: a bare NO would arrive as a string.
start_app() {
    [ -n "${APP_PID:-}" ] && { kill "$APP_PID" >/dev/null 2>&1; wait "$APP_PID" 2>/dev/null; }
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1; sleep 1
    local mark; mark=$(log_mark)
    "$APP/Contents/MacOS/Dictify Debug" -stickEnabled '<false/>' -refinementEnabled '<false/>' \
        -trainingDataCollectionEnabled '<false/>' "$@" >>"$WORK/app.out" 2>&1 &
    APP_PID=$!
    wait_for_log "$mark" "Key monitors registered" 15 \
        || die "the Debug build did not start its key monitors - give \"Dictify Debug\" Microphone and Accessibility access"
    sleep 2
}

# A fresh, empty, focused text field in front.
open_field() {
    [ -n "${FIELD_PID:-}" ] && kill "$FIELD_PID" >/dev/null 2>&1
    pkill -x textfield >/dev/null 2>&1; sleep 0.5
    "$WORK/textfield" >/dev/null 2>&1 &
    FIELD_PID=$!
    local under tries=0
    while [ "$tries" -lt 10 ]; do
        sleep 0.5
        # shellcheck disable=SC2086
        under=$("$WORK/windowat" $FIELD_POINT)
        case "$under" in textfield*) break ;; esac
        tries=$((tries+1))
    done
    # Dictify inserts into the frontmost app: if the field is not in front,
    # the dictation would land in whatever the user is working in.
    tries=0
    while [ "$(frontmost)" != "textfield" ] && [ "$tries" -lt 10 ]; do
        sleep 0.5
        tries=$((tries+1))
    done
    [ "$(frontmost)" = "textfield" ] \
        || die "the text field fixture is not in front (found: $(frontmost)) - leave the Mac alone while the run is going"
    case "$under" in
        textfield*) ;;
        *) screencapture -x "$WORK/blocked.png"
           die "the click point is covered by: $under - see $WORK/blocked.png" ;;
    esac
}

frontmost() { osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null; }

field_text() { "$WORK/axfield" | sed -n 's/.* text=//p'; }

# Holds the trigger on the field while `say` speaks the sentence, then waits
# for the dictation to end: text inserted, an error shown, or a silent idle.
# Sets MARK (log offset at the start) and SHOT (indicator screenshot path).
dictate() {  # $1 = scenario name
    MARK=$(log_mark)
    SHOT="$WORK/$1.png"
    # An error is on screen for three seconds only: photograph it as it comes.
    ( wait_for_log "$MARK" "Pipeline entered error state" 25 && sleep 0.4 \
        && screencapture -x "$WORK/$1-error.png" ) &
    # shellcheck disable=SC2086 # "x y" splits into two arguments on purpose
    "$WORK/trigger" 5 $FIELD_POINT &
    local trigger_pid=$!
    sleep 0.9
    say -r 180 "$SENTENCE"
    wait "$trigger_pid"
    # The error is up for three seconds: catch it on screen as it comes.
    if wait_for_log "$MARK" "Pipeline entered error state|insert landed|Clipboard paste|Captured [0-9]+ bytes" 20; then
        if ! wait_for_log "$MARK" "Pipeline entered error state|insert landed|Clipboard paste (landed|unknown|missed)|Transcribed with|Capture is digital silence|found no words" 15; then
            # A stall: keep the app's stacks to find out where.
            note "the dictation stalled after capture - sampling the app"
            sample "$APP_PID" 3 -file "$WORK/stall-$1.txt" >/dev/null 2>&1
            note "stacks: $WORK/stall-$1.txt"
        fi
        screencapture -x "$SHOT"
    else
        screencapture -x "$SHOT"
        note "the dictation never reached capture"
    fi
    sleep 3
}

show_trace() {
    log_lines "$MARK" | grep -E "Input device|Engine started|Captured|silent|Transcri|error state|insert landed|Clipboard paste|Failed to start" \
        | sed -E 's/^[0-9-]+ ([0-9:.]+)[^]]*\] /\1 /' | head -12 | sed 's/^/        /'
    note "screenshot: $SHOT"
    [ -f "${SHOT%.png}-error.png" ] && note "error on screen: ${SHOT%.png}-error.png"
}

device_line() { log_lines "$MARK" | grep -m1 "Input device:" | sed 's/.*Input device: //'; }
errored()     { log_lines "$MARK" | grep -m1 "Pipeline entered error state" | sed 's/.*error state: //'; }

echo "Silent microphone, end to end"
echo "App: $APP"
echo

for scenario in $SCENARIOS; do
case "$scenario" in
1)
    echo "1. A source that delivers digital silence"
    start_app -selectedInputDeviceUID "$SILENT_UID"
    open_field
    dictate silent-source
    show_trace
    log_lines "$MARK" | grep -qE "Captured [0-9]+ bytes.*peak 0(\.0+)?," && real=1 || real=0
    check "1a. the capture was digital silence (the scenario is real)" "$real"
    err=$(errored)
    note "error shown: ${err:-none}"
    echo "$err" | grep -qi "no sound" && told=1 || told=0
    check "1b. the user is told there was no sound" "$told"
    [ -z "$(field_text)" ] && empty=1 || empty=0
    check "1c. nothing was inserted" "$empty"
    ;;
2|3)
    if [ "$scenario" = 2 ]; then
        echo "2. Lid closed, System Default is the MacBook microphone"
        uid=""
    else
        echo "3. Lid closed, the MacBook microphone chosen by name"
        uid="$BUILTIN_UID"
    fi
    default=$(system_profiler SPAudioDataType 2>/dev/null | grep -B3 "Default Input Device: Yes" | head -1 | sed 's/^ *//; s/:$//')
    note "macOS default input: ${default:-unknown}"
    start_app -selectedInputDeviceUID "$uid" -debugLidClosed '<true/>'
    open_field
    dictate "lid-closed-$scenario"
    show_trace
    dev=$(device_line)
    err=$(errored)
    text=$(field_text)
    note "device used: ${dev:-none logged}"
    note "error shown: ${err:-none}"
    note "inserted: ${text:-nothing}"
    if [ -n "$dev" ] && ! echo "$dev" | grep -q "($BUILTIN_UID)"; then off=1
    elif [ -z "$dev" ] && echo "$err" | grep -qi "lid"; then off=1
    else off=0; fi
    check "${scenario}a. Dictify did not record from the MacBook microphone" "$off"
    if [ -n "$text" ] || [ -n "$err" ]; then outcome=1; else outcome=0; fi
    check "${scenario}b. the dictation landed or the user was told why not" "$outcome"
    ;;
4)
    echo "4. Lid open, the MacBook microphone chosen by name"
    start_app -selectedInputDeviceUID "$BUILTIN_UID" -debugLidClosed '<false/>'
    open_field
    dictate lid-open
    show_trace
    dev=$(device_line)
    text=$(field_text)
    note "device used: ${dev:-none logged}"
    note "inserted: ${text:-nothing}"
    echo "$dev" | grep -q "($BUILTIN_UID)" && builtin=1 || builtin=0
    check "4a. Dictify recorded from the MacBook microphone" "$builtin"
    echo "$text" | grep -qi "$KEYWORD" && landed=1 || landed=0
    check "4b. the dictation landed in the field" "$landed"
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
