#!/bin/bash
# Verifies end to end that a dictation which never reaches a text box is
# parked on the clipboard instead of being lost, and that a dictation which
# does reach one leaves the user's clipboard alone.
#
# Seven scenarios, in the order the clipboard state needs them:
#
#   1. accessibility insertion (TextEdit)  text lands, clipboard never touched
#   2. clipboard paste (browser text area) text lands, clipboard restored
#  2b. no text box on a web page (Chrome) text parked, ⌘V has it
#  2c. a page that reads every paste      reported only: what Chrome does
#   3. clipboard paste (Terminal)          text lands, not the old clipboard
#   4. nothing focused to take it (Finder) text parked, concealed, ⌘V has it
#   5. the park expires                    the user's own clipboard comes back
#
# Needs: the Debug build, an unlocked screen, a microphone and speakers (the
# dictation is spoken with `say`), and a Groq API key already set up in the
# com.dictify.app.debug domain.
#
# Usage: scripts/verify-clipboard-parking.sh [--quick]
#        --quick skips the expiry wait (scenario 5).

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

QUICK=0
[ "${1:-}" = "--quick" ] && QUICK=1

APP="build-debug/Build/Products/Debug/Dictify Debug.app"
FIXTURES="scripts/fixtures/clipboard-parking"
WORK="${TMPDIR:-/tmp}/dictify-clipboard-parking"
SENTENCE="Please park this dictation on the clipboard"
# Speech to text hears "clipboard" as "click board" at times; "dictation"
# comes through every time.
KEYWORD="dictation"
PARK_SECONDS=$(sed -n 's/.*parkDuration: TimeInterval = \([0-9]*\) \* 60.*/\1/p' Dictify/Utilities/Constants.swift)
PARK_SECONDS=$(( ${PARK_SECONDS:-5} * 60 ))

pass=0 fail=0 skip=0
check()  { if [ "$2" = 1 ]; then printf '  PASS  %s\n' "$1"; pass=$((pass+1));
           else printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); fi; }
skipped(){ printf '  SKIP  %s (%s)\n' "$1" "$2"; skip=$((skip+1)); }
note()   { printf '        %s\n' "$1"; }
die()    { printf 'ABORT: %b\n' "$1" >&2; exit 2; }   # %b: messages may carry \n

# ---------------------------------------------------------------- preflight

[ -d "$APP" ] || die "no Debug build at $APP - run: xcodebuild -project Dictify.xcodeproj -scheme Dictify -configuration Debug -derivedDataPath build-debug CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO build\n(ENABLE_DEBUG_DYLIB=NO matters: the stub Xcode builds otherwise exits as soon as the shell that started it does)"
if ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | grep -q true; then
    die "the screen is locked - a dictation cannot be inserted into anything"
fi
[ "$(defaults read com.dictify.app.debug dictify.hasAPIKey 2>/dev/null)" = "1" ] \
    || die "no API key in the com.dictify.app.debug domain - set one up in the Debug app first"
[ "$(defaults read com.dictify.app.debug middleMouseEnabled 2>/dev/null)" != "0" ] \
    || die "middleMouseEnabled is off in the Debug domain - the harness triggers dictations with a middle click"


rm -rf "$WORK"; mkdir -p "$WORK" || die "cannot make $WORK"
for tool in trigger pbstate axfield; do
    xcrun swiftc -O "$FIXTURES/$tool.swift" -o "$WORK/$tool" 2>"$WORK/$tool.build" \
        || { cat "$WORK/$tool.build"; die "could not build $tool"; }
done

# The installed app answers the same middle click, so it would insert the
# dictation a second time. Put it back at the end.
RELAUNCH=0
if pgrep -f "/Applications/Dictify.app" >/dev/null; then
    osascript -e 'tell application "Dictify" to quit' >/dev/null 2>&1
    sleep 2
    RELAUNCH=1
fi
pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1; sleep 1

# The user's own clipboard is theirs: every item and type goes back at the end.
"$WORK/pbstate" --save "$WORK/user-clipboard.plist" >/dev/null 2>&1

VOLUME_WAS=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null)
osascript -e 'set volume output volume 55' >/dev/null 2>&1

cleanup() {
    [ -n "${TERM_TTY:-}" ] && pkill -t "${TERM_TTY#/dev/}" >/dev/null 2>&1
    [ -n "${APP_PID:-}" ] && kill "$APP_PID" >/dev/null 2>&1
    [ -f "$WORK/user-clipboard.plist" ] && "$WORK/pbstate" --load "$WORK/user-clipboard.plist" >/dev/null 2>&1
    [ -n "$VOLUME_WAS" ] && osascript -e "set volume output volume $VOLUME_WAS" >/dev/null 2>&1
    osascript -e 'tell application "TextEdit" to close every document without saving' >/dev/null 2>&1
    pkill -f "user-data-dir=$WORK/chrome" >/dev/null 2>&1
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1
    [ "$RELAUNCH" = 1 ] && open -a /Applications/Dictify.app >/dev/null 2>&1
}
trap cleanup EXIT

# Launched straight, not through open(1): open(1) hands the request to
# LaunchServices, which can start a stale copy of the bundle instead.
#
# -stickEnabled NO: launched straight, the app is not its own responsible
# process for privacy checks - whatever started this shell is. When that app
# has no NSBluetoothAlwaysUsageDescription, the VoiceStick's Bluetooth start
# aborts Dictify at launch. The argument applies to this process only; the
# saved setting is left alone.
"$PWD/$APP/Contents/MacOS/Dictify Debug" -stickEnabled NO >"$WORK/app.out" 2>&1 &
APP_PID=$!
APP_STARTED_AT=$(date +%s)
sleep 6
kill -0 "$APP_PID" 2>/dev/null || { cat "$WORK/app.out"; die "the Debug app did not stay up"; }
# The Debug build carries its own TCC grants, and an unsigned rebuild can lose
# them. Without microphone AND accessibility the app never starts its key
# monitors, so a middle click does nothing and every scenario below would time
# out with nothing to show for it.
/usr/bin/log show --last "$(( $(date +%s) - APP_STARTED_AT + 8 ))s" \
    --predicate 'subsystem == "com.dictify.app"' --style compact 2>/dev/null \
    | grep -q "Dictify Debug.*Key monitors registered" \
    || die "the Debug build did not start its key monitors - give \"Dictify Debug\" Microphone and Accessibility access in System Settings > Privacy & Security, then run this again"
LOG="$WORK/dictify.log"
: >"$LOG"

# ------------------------------------------------------------------ helpers

# `log show` snapshots rather than `log stream`: streaming into a file
# block-buffers, so nothing shows up until the stream is closed.
logs_since() {  # $1 = epoch seconds the window starts at
    /usr/bin/log show --last "$(( $(date +%s) - $1 + 2 ))s" \
        --predicate 'subsystem == "com.dictify.app"' --style compact 2>/dev/null \
        | grep "Dictify Debug"
}

pb_text()        { "$WORK/pbstate" | sed -n 's/^text=//p'; }
pb_concealed()   { "$WORK/pbstate" | sed -n 's/.*concealed=\([a-z]*\).*/\1/p' | head -1; }
pb_change()      { "$WORK/pbstate" | sed -n 's/^changeCount=\([0-9]*\).*/\1/p'; }
frontmost()      { osascript -e 'tell application "System Events" to get bundle identifier of first process whose frontmost is true' 2>/dev/null; }

# Brings an app to the front and waits until it really is there: whatever
# window the run was started from can take the focus straight back.
focus_app() {   # $1 = app name for AppleScript, $2 = bundle id
    local tries=0
    while [ "$tries" -lt 10 ]; do
        osascript -e "tell application \"$1\" to activate" >/dev/null 2>&1
        sleep 0.8
        [ "$(frontmost)" = "$2" ] && return 0
        tries=$((tries+1))
    done
    return 1
}

# Speaks SENTENCE while the trigger holds the middle button down.
# $2, optional: "x y" to click at, see trigger.swift. Default: the pointer.
dictate() {
    local expected_front="$1"
    local front; front=$(frontmost)
    [ "$front" = "$expected_front" ] || die "expected $expected_front in front, found ${front:-nothing} - refusing to dictate into it"
    DICTATION_AT=$(date +%s)
    # shellcheck disable=SC2086 # "x y" splits into two arguments on purpose
    "$WORK/trigger" 5 ${2:-} &
    local trigger_pid=$!
    sleep 0.9
    say -r 180 "$SENTENCE"
    wait "$trigger_pid"
    # Wait for the pipeline to report where the text went.
    local waited=0
    while [ "$waited" -lt 12 ]; do
        if logs_since "$DICTATION_AT" | grep -qE 'Clipboard paste (landed|unknown|missed)|Dictation parked|Pipeline error|Skipped clipboard paste|Correction watch'; then
            sleep 1.5   # let the verdict's follow-up (release / park) settle
            logs_since "$DICTATION_AT" >>"$LOG"
            return 0
        fi
        sleep 1
        waited=$((waited+1))
    done
    logs_since "$DICTATION_AT" >>"$LOG"
    return 1
}

SENTINEL="dictify-sentinel-$(date +%s)"
reset_clipboard() {
    osascript -e "set the clipboard to \"$SENTINEL\"" >/dev/null 2>&1
    sleep 0.4
}

echo "Clipboard parking, end to end"
echo "  park window: ${PARK_SECONDS}s   sentence: \"$SENTENCE\""
echo

# ------------------------------------------- 1. accessibility insertion path
echo "1. a dictation that lands through accessibility (TextEdit)"
reset_clipboard
before_change=$(pb_change)
osascript -e 'tell application "TextEdit" to make new document' >/dev/null 2>&1
focus_app "TextEdit" "com.apple.TextEdit" || die "TextEdit would not come to the front"
sleep 1.5
dictate "com.apple.TextEdit" || { note "the pipeline never reported an insertion"; fail=$((fail+1)); }
typed=$(osascript -e 'tell application "TextEdit" to get text of front document' 2>/dev/null | tr -d '\n')
note "document: \"$typed\""
echo "$typed" | grep -qi "$KEYWORD" && landed=1 || landed=0
check "the dictation reached the document" "$landed"
[ "$(pb_change)" = "$before_change" ] && untouched=1 || untouched=0
check "the clipboard was never touched" "$untouched"
note "clipboard: \"$(pb_text)\""
echo

# ------------------------------------------------- 2. clipboard paste path
echo "2. a dictation that lands through a ⌘V (browser text area)"
cat > "$WORK/field.html" <<'HTML'
<!doctype html><title>Dictify paste target</title>
<body style="font:14px -apple-system;padding:40px">
<textarea autofocus style="font-size:14px;width:100%;height:70vh;box-sizing:border-box"></textarea>
</body>
HTML
# The text area fills the page and the trigger clicks inside it: a middle
# click beside it would move Chrome's focus off it (see trigger.swift).
chrome_field_point() {
    osascript -e 'tell application "Google Chrome" to get bounds of front window' 2>/dev/null \
        | awk -F', *' '{ printf "%d %d", ($1+$3)/2, $2+($4-$2)*0.55 }'
}
# A throwaway Chrome profile: its own window, no session of the user's
# restored, and it is quit again at the end.
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
if [ -x "$CHROME" ]; then
    "$CHROME" --user-data-dir="$WORK/chrome" --no-first-run --no-default-browser-check \
              --new-window "$WORK/field.html" >/dev/null 2>&1 &
    sleep 6
    focus_app "Google Chrome" "com.google.Chrome" || die "Chrome would not come to the front"
    reset_clipboard
    dictate "com.google.Chrome" "$(chrome_field_point)" || { note "the pipeline never reported an insertion"; fail=$((fail+1)); }
    field=$("$WORK/axfield")
    note "focused field: $field"
    echo "$field" | grep -qi "text=.*$KEYWORD" && webLanded=1 || webLanded=0
    check "the dictation reached the web text area" "$webLanded"
    sleep 2
    [ "$(pb_text)" = "$SENTINEL" ] && restored=1 || restored=0
    check "the user's clipboard was put back" "$restored"
    note "clipboard: \"$(pb_text)\""
    logs_since "$DICTATION_AT" | grep -oE "Clipboard paste (landed|unknown|missed) \([^)]*\)" | tail -1 | sed 's/^/        verdict: /'
    logs_since "$DICTATION_AT" | grep -oE "Clipboard (read|not read)[^$]*" | tail -1 | sed 's/^/        /'
else
    skipped "a dictation that lands through a \u2318V" "Google Chrome is not installed"
    skipped "the user's clipboard was put back" "Google Chrome is not installed"
fi
echo

# ------------------------------- 2b. a web page with no text box (Chrome)
# The page itself has focus (AXWebArea). Chrome gives no reliable focus to
# accessibility, so only the clipboard can tell that nothing took the paste.
# This is how dictations were lost on YouTube and ChatGPT pages in 1.33.
echo "2b. a dictation with no text box on a web page (Chrome)"
if [ -x "$CHROME" ]; then
    cat > "$WORK/page.html" <<'HTML'
<!doctype html><title>Dictify no text box</title>
<body style="font:14px -apple-system;padding:40px"><p>Nothing here takes text.</p></body>
HTML
    "$CHROME" --user-data-dir="$WORK/chrome" --new-window "$WORK/page.html" >/dev/null 2>&1 &
    sleep 4
    focus_app "Google Chrome" "com.google.Chrome" || die "Chrome would not come to the front"
    reset_clipboard
    dictate "com.google.Chrome" || { note "the pipeline never reported an insertion"; fail=$((fail+1)); }
    note "focused: $("$WORK/axfield")"
    logs_since "$DICTATION_AT" | grep -oE "Clipboard paste (landed|unknown|missed)[^$]*" | tail -1 | sed 's/^/        /'
    logs_since "$DICTATION_AT" | grep -oE "Clipboard (read|not read)[^$]*" | tail -1 | sed 's/^/        /'
    logs_since "$DICTATION_AT" | grep -q "Dictation parked on the clipboard" && webParked=1 || webParked=0
    check "the dictation was parked" "$webParked"
    echo "$(pb_text)" | grep -qi "$KEYWORD" && webHasText=1 || webHasText=0
    check "\u2318V would paste the dictation" "$webHasText"
    note "clipboard: \"$(pb_text)\""
else
    skipped "the dictation was parked" "Google Chrome is not installed"
    skipped "\u2318V would paste the dictation" "Google Chrome is not installed"
fi
echo

# ------------------ 2c. a web page that reads every paste, no text box (Chrome)
# Some pages (ChatGPT, for pasted files) listen for paste on the whole
# document. Such a page reads the clipboard without inserting anything, so
# the clipboard alone would call this a paste that landed. Reported, not
# judged: it records what Chrome does so the limit is known.
echo "2c. a web page that reads every paste, with no text box (Chrome)"
if [ -x "$CHROME" ]; then
    cat > "$WORK/listener.html" <<'HTML'
<!doctype html><title>Dictify paste listener</title>
<body style="font:14px -apple-system;padding:40px"><p id="out">No paste yet.</p>
<script>
document.addEventListener('paste', e => {
  const text = e.clipboardData.getData('text/plain');
  document.title = 'pasted ' + text.length;
  document.getElementById('out').textContent = 'The page read ' + text.length + ' characters.';
});
</script></body>
HTML
    "$CHROME" --user-data-dir="$WORK/chrome" --new-window "$WORK/listener.html" >/dev/null 2>&1 &
    sleep 4
    focus_app "Google Chrome" "com.google.Chrome" || die "Chrome would not come to the front"
    reset_clipboard
    dictate "com.google.Chrome" || { note "the pipeline never reported an insertion"; fail=$((fail+1)); }
    note "page title: $(osascript -e 'tell application "Google Chrome" to get title of active tab of front window' 2>/dev/null)"
    logs_since "$DICTATION_AT" | grep -oE "Clipboard paste (landed|unknown|missed)[^$]*" | tail -1 | sed 's/^/        /'
    logs_since "$DICTATION_AT" | grep -oE "Clipboard (read|not read)[^$]*" | tail -1 | sed 's/^/        /'
    note "clipboard: \"$(pb_text)\""
    pkill -f "user-data-dir=$WORK/chrome" >/dev/null 2>&1
fi
echo

# ---------------------------------------------- 3. clipboard paste, terminal
# A terminal is never probed (its scrollback may hold secrets), so the paste
# verifier cannot see the text land. The clipboard must still be held long
# enough for the terminal to read it: restored too early, the terminal pastes
# the user's old clipboard instead of the dictation.
echo "3. a dictation that lands through a ⌘V (Terminal)"
reset_clipboard
# The tab runs cat, not a shell: whatever is pasted is only echoed, never run.
TERM_TTY=$(osascript -e 'tell application "Terminal"
    set t to do script "clear; exec /bin/cat"
    return tty of t
end tell' 2>/dev/null)
focus_app "Terminal" "com.apple.Terminal" || die "Terminal would not come to the front"
sleep 1.5
dictate "com.apple.Terminal" || { note "the pipeline never reported an insertion"; fail=$((fail+1)); }
received=$(osascript -e 'tell application "Terminal" to get contents of selected tab of front window' 2>/dev/null \
    | sed '/^[[:space:]]*$/d' | tr '\n' ' ')
note "terminal: \"$received\""
echo "$received" | grep -qi "$KEYWORD" && termLanded=1 || termLanded=0
check "the dictation reached the terminal" "$termLanded"
echo "$received" | grep -q "$SENTINEL" && termOld=1 || termOld=0
[ "$termOld" = 0 ] && termClean=1 || termClean=0
check "the terminal did not get the user's old clipboard" "$termClean"
[ "$(pb_text)" = "$SENTINEL" ] && termRestored=1 || termRestored=0
check "the user's clipboard was put back" "$termRestored"
logs_since "$DICTATION_AT" | grep -oE "Clipboard paste (landed|unknown|missed) \([^)]*\)" | tail -1 | sed 's/^/        verdict: /'
[ -n "$TERM_TTY" ] && pkill -t "${TERM_TTY#/dev/}" >/dev/null 2>&1
TERM_TTY=""
echo

# -------------------------------------------- 4. nothing focused to take it
echo "4. a dictation with nothing focused to take it (Finder)"
reset_clipboard
osascript -e 'tell application "Finder" to make new Finder window' >/dev/null 2>&1
focus_app "Finder" "com.apple.finder" || die "Finder would not come to the front"
sleep 1.5
dictate "com.apple.finder" || { note "the pipeline never reported an insertion"; fail=$((fail+1)); }
parked_text=$(pb_text)
note "clipboard: \"$parked_text\""
note "focused: $("$WORK/axfield")"
logs_since "$DICTATION_AT" | grep -oE "(Clipboard paste (landed|unknown|missed)|Accessibility insert [a-z]+ via [a-z ]+)[^$]*" | tail -1 | sed 's/^/        /'

# Either path proves it: Finder's file list takes the accessibility write
# and shows nothing (unconfirmed, parked without a ⌘V), or the ⌘V is seen
# to go nowhere.
logs_since "$DICTATION_AT" | grep -qE "Clipboard paste missed|Accessibility insert unconfirmed" && sawMiss=1 || sawMiss=0
check "the dictation was seen not to reach a field" "$sawMiss"
logs_since "$DICTATION_AT" | grep -q "Dictation parked on the clipboard" && sawPark=1 || sawPark=0
check "the dictation was parked" "$sawPark"
echo "$parked_text" | grep -qi "$KEYWORD" && hasText=1 || hasText=0
check "⌘V would paste the dictation" "$hasText"
[ "$(pb_concealed)" = "yes" ] && concealed=1 || concealed=0
check "it is marked concealed, so clipboard managers skip it" "$concealed"
[ "$parked_text" != "$SENTINEL" ] && replaced=1 || replaced=0
check "it replaced the clipboard rather than being dropped" "$replaced"
echo

# --------------------------------------------------------- 5. the park expires
echo "5. the park expires after ${PARK_SECONDS}s"
if [ "$QUICK" = 1 ]; then
    skipped "the dictation is still there a minute in" "--quick"
    skipped "the user's own clipboard comes back" "--quick"
else
    sleep 60
    still=$(pb_text)
    echo "$still" | grep -qi "$KEYWORD" && stillThere=1 || stillThere=0
    check "the dictation is still there a minute in" "$stillThere"
    remaining=$(( PARK_SECONDS - 60 + 20 ))
    note "waiting ${remaining}s for the park to expire"
    sleep "$remaining"
    [ "$(pb_text)" = "$SENTINEL" ] && expired=1 || expired=0
    check "the user's own clipboard comes back" "$expired"
    note "clipboard: \"$(pb_text)\""
    logs_since "$DICTATION_AT" | grep -q "Parked dictation expired" && loggedExpiry=1 || loggedExpiry=0
    check "the expiry was logged" "$loggedExpiry"
fi
echo

# -------------------------------------------------------------------- result
printf 'log: %s\n\n' "$LOG"
if [ "$fail" -eq 0 ]; then
    echo "PASS - $pass checks, $skip skipped"
else
    echo "FAIL - $fail of $((pass+fail)) checks failed, $skip skipped"
fi
exit "$fail"
