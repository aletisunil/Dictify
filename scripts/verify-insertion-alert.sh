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
# Needs: the Debug build, an unlocked screen, a microphone and speakers (the
# dictation is spoken with `say`), and a Parakeet model chosen and installed
# in the com.dictify.app.debug domain (the run makes no network request).
#
# Usage: scripts/verify-insertion-alert.sh
#        DICTIFY_APP=/path/to/Dictify\ Debug.app scripts/verify-insertion-alert.sh
# The run's output is also written to $TMPDIR/dictify-insertion-alert/report.txt

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APP="${DICTIFY_APP:-$PWD/build-debug/Build/Products/Debug/Dictify Debug.app}"
WORK="${TMPDIR:-/tmp}/dictify-insertion-alert"
HISTORY="$HOME/Library/Application Support/Dictify-Debug/history.json"
SENTENCE="Please keep this dictation out of the password field"
SECOND_SENTENCE="This is the second dictation"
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
[ "$(defaults read com.dictify.app.debug middleMouseEnabled 2>/dev/null)" != "0" ] \
    || die "middleMouseEnabled is off in the Debug domain - the harness triggers dictations with a middle click"

rm -rf "$WORK"; mkdir -p "$WORK" || die "cannot make $WORK"
exec > >(tee "$WORK/report.txt") 2>&1

xcrun swiftc -O scripts/fixtures/clipboard-parking/trigger.swift -o "$WORK/trigger" 2>"$WORK/build.txt" \
    && xcrun swiftc -O scripts/fixtures/clipboard-parking/pbstate.swift -o "$WORK/pbstate" 2>>"$WORK/build.txt" \
    && xcrun swiftc -O scripts/fixtures/insertion-alert/securefield.swift -o "$WORK/securefield" 2>>"$WORK/build.txt" \
    && xcrun swiftc -O scripts/fixtures/insertion-alert/windowat.swift -o "$WORK/windowat" 2>>"$WORK/build.txt" \
    || { cat "$WORK/build.txt"; die "could not build the fixtures"; }

# The installed app answers the same middle click. Put it back at the end.
RELAUNCH=0
if pgrep -f "/Applications/Dictify.app" >/dev/null; then
    osascript -e 'tell application "Dictify" to quit' >/dev/null 2>&1
    sleep 2
    RELAUNCH=1
fi
pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1; sleep 1

# The dictation is parked on the clipboard; the user's own clipboard goes back.
"$WORK/pbstate" --save "$WORK/user-clipboard.plist" >/dev/null 2>&1
VOLUME_WAS=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null)
osascript -e 'set volume output volume 55' >/dev/null 2>&1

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

cleanup() {
    dismiss_alerts
    [ -n "${FIELD_PID:-}" ] && kill "$FIELD_PID" >/dev/null 2>&1
    [ -n "${APP_PID:-}" ] && kill "$APP_PID" >/dev/null 2>&1
    [ -f "$WORK/user-clipboard.plist" ] && "$WORK/pbstate" --load "$WORK/user-clipboard.plist" >/dev/null 2>&1
    [ -n "$VOLUME_WAS" ] && osascript -e "set volume output volume $VOLUME_WAS" >/dev/null 2>&1
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1
    [ "$RELAUNCH" = 1 ] && open -a /Applications/Dictify.app >/dev/null 2>&1
}
trap cleanup EXIT

# Launched straight, not through open(1), which can start a stale bundle.
# -stickEnabled NO: see verify-clipboard-parking.sh. Refinement and training
# mode are off for this process only (the saved settings are left alone): the
# alert does not depend on them, and with them off the run needs no network
# and no API key, so a Keychain prompt for an unsigned rebuild cannot stall it.
# The values are property lists: a bare NO would arrive as a string.
"$APP/Contents/MacOS/Dictify Debug" -stickEnabled '<false/>' -refinementEnabled '<false/>' \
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

frontmost() { osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null; }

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

# Holds the trigger on the password field while `say` speaks $1. Clicking
# there, not at the pointer, keeps the click off the alert. Sets SPOKEN_AT.
FIELD_POINT="270 172"   # see securefield.swift
speak_dictation() {
    # A window over the field (a system prompt, a Dictify window) would take
    # the click, and its release would never reach Dictify's trigger monitor.
    # That is not the scenario under test, so stop and say what it was.
    local under
    # shellcheck disable=SC2086
    under=$("$WORK/windowat" $FIELD_POINT)
    case "$under" in
        securefield*) ;;
        *) screencapture -x "$WORK/blocked.png"
           die "the click point is covered by: $under - see $WORK/blocked.png" ;;
    esac
    SPOKEN_AT=$(date +%s)
    # shellcheck disable=SC2086 # "x y" splits into two arguments on purpose
    "$WORK/trigger" 5 $FIELD_POINT &
    local trigger_pid=$!
    sleep 0.9
    say -r 180 "$1"
    wait "$trigger_pid"
}

wait_for_log() {  # $1 = since, $2 = regex, $3 = seconds
    local waited=0
    while [ "$waited" -lt "$3" ]; do
        logs_since "$1" | grep -qE "$2" && return 0
        sleep 1
        waited=$((waited+1))
    done
    return 1
}

# Newest history entry: "<epoch> <text>", or nothing.
newest_history() {
    python3 - "$HISTORY" <<'PY' 2>/dev/null
import json, sys, datetime
records = json.load(open(sys.argv[1]))
if records:
    r = records[0]
    when = datetime.datetime.fromisoformat(r["date"].replace("Z", "+00:00")).timestamp()
    print(int(when), r.get("refinedText", ""))
PY
}

echo "Insertion alert, end to end"
echo

# ------------------------------------------------ the dictation that fails
"$WORK/securefield" >/dev/null 2>&1 &
FIELD_PID=$!
sleep 3
[ "$(frontmost)" = "securefield" ] || die "the password field fixture is not in front (found: $(frontmost))"

speak_dictation "$SENTENCE"
FIRST_AT=$SPOKEN_AT
wait_for_log "$FIRST_AT" "Skipped clipboard paste into secure/protected field" 30 \
    || { logs_since "$FIRST_AT" | tail -20; die "the dictation never reached the secure-field check"; }
sleep 2

alert_up && up=1 || up=0
check "1. the alert came up" "$up"

hist=$(newest_history)
hist_time=${hist%% *}
if [ -n "$hist" ] && [ "${hist_time:-0}" -ge "$((FIRST_AT - 2))" ] && echo "$hist" | grep -qi "$KEYWORD"; then saved=1; else saved=0; fi
check "2. the dictation is in history while the alert is up" "$saved"
note "newest history entry: ${hist:-none}"

# ------------------------------------- a second dictation, alert still up
note "in front before the second dictation: $(frontmost)"
speak_dictation "$SECOND_SENTENCE"
SECOND_AT=$SPOKEN_AT
sleep 1
alert_up && still=1 || still=0
wait_for_log "$SECOND_AT" "Captured [0-9]+ bytes" 15 && recorded=1 || recorded=0
note "alert still up during the second dictation: $([ "$still" = 1 ] && echo yes || echo no)"
check "3. a second dictation recorded while the alert was up" "$recorded"
[ "$recorded" = 1 ] || { screencapture -x "$WORK/failure.png"; note "screenshot: $WORK/failure.png"; }
logs_since "$SECOND_AT" | grep -E "Trigger pressed|Engine started|Captured|Transcribed|Skipped clipboard|Clipboard paste|chat/completions →" \
    | sed -E 's/^[0-9-]+ ([0-9:.]+).*\] /\1 /' | head -12 | sed 's/^/        /'

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS - $pass checks"
else
    echo "FAIL - $fail of $((pass + fail)) checks failed"
fi
echo "Report: $WORK/report.txt"
exit "$fail"
