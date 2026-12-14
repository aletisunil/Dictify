#!/bin/bash
# Verifies end to end that a dictation made while the Mac is offline is not
# held up by the network.
#
# With a local speech model (Parakeet) the transcript is ready in under a
# second. Refinement needs Groq; offline it must fail at once, so that the raw
# transcript goes in. Before the fix the request waited for a connection for
# the whole resource timeout, three times: about nine minutes.
#
#   1. an online dictation is refined and inserted   (the setup works)
#   2. an offline dictation is inserted fast         (within OFFLINE_LIMIT seconds)
#   3. refinement was tried offline and fell back    (not skipped as too short)
#
# THIS TURNS WI-FI OFF for up to about a minute, then back on, also when the
# run fails or is stopped. It refuses to run when the Mac is online through
# anything but Wi-Fi, since turning Wi-Fi off would then not take it offline.
#
# Needs: the Debug build, an unlocked screen, a microphone and speakers (the
# dictation is spoken with `say`), a Parakeet model chosen and installed and a
# Groq API key in the com.dictify.app.debug domain.
#
# Usage: scripts/verify-offline-dictation.sh
#        DICTIFY_APP=/path/to/Dictify\ Debug.app scripts/verify-offline-dictation.sh
# The run's output is also written to $TMPDIR/dictify-offline/report.txt

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APP="${DICTIFY_APP:-$PWD/build-debug/Build/Products/Debug/Dictify Debug.app}"
WORK="${TMPDIR:-/tmp}/dictify-offline"
OFFLINE_LIMIT=10     # seconds from release to insertion that count as a pass
OFFLINE_WAIT=45      # how long to wait for it before giving up
# Both long enough, and the first with a filler, so refinement is not skipped
# as a short clean utterance. Parakeet hears "offline" as "on the screen" at
# times; "dictation" comes through.
ONLINE_SENTENCE="So um this is the warm up dictation for the test"
OFFLINE_SENTENCE="Please insert this dictation while the Mac has no internet"
KEYWORD="dictation"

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
case "$(defaults read com.dictify.app.debug transcriptionProvider 2>/dev/null)" in
    parakeet*) ;;
    *) die "choose a Parakeet model in the Debug app first - this run checks the local-model path" ;;
esac
[ "$(defaults read com.dictify.app.debug middleMouseEnabled 2>/dev/null)" != "0" ] \
    || die "middleMouseEnabled is off in the Debug domain - the harness triggers dictations with a middle click"
WIFI=$(networksetup -listallhardwareports | awk '/Hardware Port: Wi-Fi/{getline; print $2}')
[ -n "$WIFI" ] || die "this Mac has no Wi-Fi port"
[ "$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')" = "$WIFI" ] \
    || die "the Mac is not online through Wi-Fi ($WIFI) - turning Wi-Fi off would not take it offline"
online() { curl -s -o /dev/null --max-time 4 https://api.groq.com/openai/v1/models; }
online || die "the Mac cannot reach api.groq.com to begin with"

rm -rf "$WORK"; mkdir -p "$WORK" || die "cannot make $WORK"
exec > >(tee "$WORK/report.txt") 2>&1

xcrun swiftc -O scripts/fixtures/clipboard-parking/trigger.swift -o "$WORK/trigger" 2>"$WORK/build.txt" \
    || { cat "$WORK/build.txt"; die "could not build the trigger"; }

RELAUNCH=0
if pgrep -f "/Applications/Dictify.app" >/dev/null; then
    osascript -e 'tell application "Dictify" to quit' >/dev/null 2>&1
    sleep 2
    RELAUNCH=1
fi
pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1; sleep 1
VOLUME_WAS=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null)
osascript -e 'set volume output volume 55' >/dev/null 2>&1

wifi_on() {
    networksetup -setairportpower "$WIFI" on >/dev/null 2>&1
    local waited=0
    while [ "$waited" -lt 60 ] && ! online; do sleep 2; waited=$((waited+2)); done
}
cleanup() {
    [ "$(networksetup -getairportpower "$WIFI" | awk '{print $NF}')" = "On" ] || wifi_on
    [ -n "${APP_PID:-}" ] && kill "$APP_PID" >/dev/null 2>&1
    [ -n "$VOLUME_WAS" ] && osascript -e "set volume output volume $VOLUME_WAS" >/dev/null 2>&1
    osascript -e 'tell application "TextEdit" to close every document without saving' >/dev/null 2>&1
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1
    [ "$RELAUNCH" = 1 ] && open -a /Applications/Dictify.app >/dev/null 2>&1
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Launched straight, not through open(1), which can start a stale bundle.
# Refinement is on and training mode off for this process only; the values
# are property lists, since a bare NO would arrive as a string.
"$APP/Contents/MacOS/Dictify Debug" -stickEnabled '<false/>' -refinementEnabled '<true/>' \
    -trainingDataCollectionEnabled '<false/>' >"$WORK/app.out" 2>&1 &
APP_PID=$!
APP_STARTED_AT=$(date +%s)
sleep 6
kill -0 "$APP_PID" 2>/dev/null || { cat "$WORK/app.out"; die "the Debug app did not stay up"; }

logs_since() {  # $1 = epoch seconds the window starts at
    /usr/bin/log show --last "$(( $(date +%s) - $1 + 2 ))s" \
        --predicate 'subsystem == "com.dictify.app"' --style compact 2>/dev/null \
        | grep "Dictify Debug"
}
logs_since "$APP_STARTED_AT" | grep -q "Key monitors registered" \
    || die "the Debug build did not start its key monitors - give \"Dictify Debug\" Microphone and Accessibility access"

frontmost() { osascript -e 'tell application "System Events" to get bundle identifier of first process whose frontmost is true' 2>/dev/null; }
doc_text()  { osascript -e 'tell application "TextEdit" to get text of front document' 2>/dev/null | tr -d '\n'; }

focus_textedit() {
    local tries=0
    while [ "$tries" -lt 10 ]; do
        osascript -e 'tell application "TextEdit" to activate' >/dev/null 2>&1
        sleep 0.8
        [ "$(frontmost)" = "com.apple.TextEdit" ] && return 0
        tries=$((tries+1))
    done
    return 1
}

# Holds the trigger while `say` speaks $1. Sets RELEASED_AT (epoch, float).
speak_dictation() {
    "$WORK/trigger" 5 &
    local trigger_pid=$!
    sleep 0.9
    say -r 180 "$1"
    wait "$trigger_pid"
    RELEASED_AT=$(python3 -c 'import time; print(time.time())')
}

# Seconds from release until the document holds $1, or nothing on timeout.
seconds_until_inserted() {  # $1 = keyword, $2 = seconds to wait
    local deadline; deadline=$(( $(date +%s) + $2 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if doc_text | grep -qi "$1"; then
            python3 -c "import time; print(f'{time.time() - $RELEASED_AT:.1f}')"
            return 0
        fi
        sleep 0.25
    done
    return 1
}

echo "Offline dictation, end to end ($APP)"
echo

osascript -e 'tell application "TextEdit" to make new document' >/dev/null 2>&1
focus_textedit || die "TextEdit would not come to the front"
sleep 1

# ------------------------------------------------------------ 1. online
ONLINE_AT=$(date +%s)
speak_dictation "$ONLINE_SENTENCE"
# The first dictation also loads the speech model, which can take 15 s.
took=$(seconds_until_inserted "$KEYWORD" 40) && inserted=1 || inserted=0
logs_since "$ONLINE_AT" | grep -q "chat/completions → 200" && refined=1 || refined=0
check "1. an online dictation was refined and inserted" "$([ "$inserted$refined" = 11 ] && echo 1 || echo 0)"
note "inserted after: ${took:-never}s   refined: $([ "$refined" = 1 ] && echo yes || echo no)   document: \"$(doc_text)\""
# Every unsigned rebuild has a new signature, so macOS asks again before it
# lets the app read the Groq key, and the dictation waits on that prompt.
[ "$inserted$refined" = 11 ] || die "the online dictation did not complete. If macOS asked whether \"Dictify Debug\" may use the \"Dictify\" keychain item, choose Always Allow and run again - the offline step would measure that prompt, not the network"

osascript -e 'tell application "TextEdit" to set text of front document to ""' >/dev/null 2>&1
focus_textedit || die "TextEdit would not come to the front"

# ------------------------------------------------------------ 2. offline
networksetup -setairportpower "$WIFI" off || die "could not turn Wi-Fi off"
waited=0
while online && [ "$waited" -lt 10 ]; do sleep 1; waited=$((waited+1)); done
online && die "still online with Wi-Fi off"
note "Wi-Fi off"

OFFLINE_AT=$(date +%s)
speak_dictation "$OFFLINE_SENTENCE"
took=$(seconds_until_inserted "$KEYWORD" "$OFFLINE_WAIT") && inserted=1 || inserted=0
wifi_on
note "Wi-Fi on again"

fast=0
[ "$inserted" = 1 ] && python3 -c "import sys; sys.exit(0 if $took <= $OFFLINE_LIMIT else 1)" && fast=1
check "2. an offline dictation was inserted within ${OFFLINE_LIMIT}s" "$fast"
note "inserted after: ${took:-not within ${OFFLINE_WAIT}}s   document: \"$(doc_text)\""
logs_since "$OFFLINE_AT" | grep -q "Refinement failed" && fellback=1 || fellback=0
check "3. refinement was tried offline and fell back to the transcript" "$fellback"
logs_since "$OFFLINE_AT" | grep -E "Recorded|Transcribed|chat/completions|offline:|network error|Refinement failed" \
    | sed -E 's/^[0-9-]+ ([0-9:.]+).*\] /\1 /' | head -10 | sed 's/^/        /'

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS - $pass checks"
else
    echo "FAIL - $fail of $((pass + fail)) checks failed"
fi
echo "Report: $WORK/report.txt"
exit "$fail"
