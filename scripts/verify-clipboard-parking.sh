#!/bin/bash
# Verifies end to end that a dictation which never reaches a text box is
# parked on the clipboard instead of being lost, and that a dictation which
# does reach one leaves the user's clipboard alone.
#
# The scenarios:
#
#   1   accessibility insertion (a text area)  lands, clipboard never touched
#   2   clipboard paste (browser text area)    lands, clipboard restored
#   2b  no text box on a web page (Chrome)     parked, ⌘V has it
#   2c  a page that reads every paste          reported only: what Chrome does
#   3   clipboard paste (Terminal)             lands, not the old clipboard
#   4   nothing focused to take it (Finder)    parked, concealed, ⌘V has it
#   5   the park expires (takes 5 minutes)     the user's own clipboard is back
#
# Needs: the Debug build, an unlocked screen, Parakeet V2 downloaded in the
# Debug app, and "Dictify Debug" allowed Microphone and Accessibility access.
# 2, 2b and 2c are skipped without Google Chrome.
#
# Usage: scripts/verify-clipboard-parking.sh [1] [2] [2b] [2c] [3] [4] [5]
#        scripts/verify-clipboard-parking.sh --quick      all but 5
# Output: $TMPDIR/dictify-clipboard-parking/ - report.txt and the app's log.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

SENTENCE="Please park this dictation on the clipboard"
# Speech to text hears "clipboard" as "click board" at times; "dictation"
# comes through every time.
KEYWORD="dictation"
PARK_SECONDS=$(sed -n 's/.*parkDuration: TimeInterval = \([0-9]*\) \* 60.*/\1/p' Dictify/Utilities/Constants.swift)
PARK_SECONDS=$(( ${PARK_SECONDS:-5} * 60 ))
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
SENTINEL="dictify-sentinel-$(date +%s)"

[ "${1:-}" = --quick ] && set -- 1 2 2b 2c 3 4
choose_scenarios "1 2 2b 2c 3 4 5" "$@"
begin clipboard-parking
give_model parakeet-tdt-0.6b-v2
take_over
borrow_clipboard
start_app

pb_text()      { "$TOOLS/pbstate" | sed -n 's/^text=//p'; }
pb_concealed() { "$TOOLS/pbstate" | sed -n 's/.*concealed=\([a-z]*\).*/\1/p' | head -1; }
pb_change()    { "$TOOLS/pbstate" | sed -n 's/^changeCount=\([0-9]*\).*/\1/p'; }
reset_clipboard() { PARKED_AT=""; osascript -e "set the clipboard to \"$SENTINEL\"" >/dev/null 2>&1; sleep 0.4; }
verdicts() {
    note "$(log_line "(Clipboard paste (landed|unknown|missed)|Accessibility insert [a-z]+ via).*")"
    note "$(log_line "Clipboard (read|not read).*")"
}

# Opens a page in a Chrome of the test's own: a throwaway profile, with none of
# the user's windows or sign-ins, that is quit at the end. The user's Chrome
# has the same name, so the window is known by its title and by its process.
CHROME_PID=""
open_page() {  # $1 = page name; its HTML comes on standard input
    cat >"$WORK/$1.html"
    "$CHROME" --user-data-dir="$WORK/chrome" --no-first-run --no-default-browser-check \
        --new-window "$WORK/$1.html" >/dev/null 2>&1 &
    if [ -z "$CHROME_PID" ]; then
        CHROME_PID=$!
        at_end 'stop "$CHROME_PID"; rm -rf "$WORK/chrome"'
    fi
    disown $!
    TARGET="Google Chrome"
    for _ in $(seq 1 40); do
        sleep 0.5
        chrome_window | grep -q "Dictify test: $1" && { sleep 1; return; }
        osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $CHROME_PID) to true" >/dev/null 2>&1
    done
    blocked "the test's Chrome window \"$1\" is not in front"
}
# "x y title": the middle of the front window's page, if the test's Chrome is
# the app in front.
chrome_window() {
    osascript -e "tell application \"System Events\" to tell (first process whose unix id is $CHROME_PID)
        if not frontmost then return \"\"
        set {x, y} to position of front window
        set {w, h} to size of front window
        return ((x + w div 2) as text) & \" \" & ((y + h * 55 div 100) as text) & \" \" & name of front window
    end tell" 2>/dev/null
}

# Opens a Terminal window that runs cat, not a shell: whatever is pasted is only
# echoed, never run. Sets TERM_WINDOW. Known by its tty, because a Terminal that
# was not running opens a window of its own as well.
open_terminal() {
    local started=0 tty
    pgrep -x Terminal >/dev/null || started=1
    tty=$(osascript -e 'tell application "Terminal" to get tty of (do script "clear; exec /bin/cat")' 2>/dev/null)
    [ -n "$tty" ] || die "Terminal opened no window"
    TERM_TTY="${tty#/dev/}"
    if [ "$started" = 1 ]; then at_end 'osascript -e "tell application \"Terminal\" to quit" >/dev/null 2>&1'
    else at_end 'osascript -e "tell application \"Terminal\" to close window id $TERM_WINDOW" >/dev/null 2>&1'; fi
    at_end 'stop "$(ps -t "$TERM_TTY" -o pid=,comm= | awk "/cat\$/ { print \$1 }")"; sleep 0.5'
    TERM_WINDOW=$(osascript -e "tell application \"Terminal\"
        repeat with w in windows
            try
                if (tty of tabs of w) contains \"$tty\" then
                    set index of w to 1
                    return id of w
                end if
            end try
        end repeat
    end tell" 2>/dev/null)
    focus_app Terminal
    sleep 1
    [ -n "$TERM_WINDOW" ] && [ "$(osascript -e 'tell application "Terminal" to get id of front window')" = "$TERM_WINDOW" ] \
        || blocked "another Terminal window is in front"
}

# Dictates with only a Finder window in front, which takes no text.
dictate_nowhere() {
    reset_clipboard
    if [ -z "${FINDER_WINDOW:-}" ]; then
        FINDER_WINDOW=$(osascript -e 'tell application "Finder" to get id of (make new Finder window)' 2>/dev/null)
        at_end 'osascript -e "tell application \"Finder\" to close Finder window id $FINDER_WINDOW" >/dev/null 2>&1'
    fi
    focus_app Finder
    sleep 1
    dictate "$SENTENCE" pointer
    wait_for_end
    PARKED_AT=$SECONDS
}

for scenario in $SCENARIOS; do
case "$scenario" in
1)
    echo "1. a dictation that lands through accessibility (a text area)"
    reset_clipboard
    before_change=$(pb_change)
    open_field area
    dictate "$SENTENCE"
    wait_for_end
    text=$(field_text)
    note "inserted: \"$text\""
    ok "the dictation was inserted" contains "$text" "$KEYWORD"
    ok "accessibility put it there" logged "Accessibility insert landed"
    expect "the clipboard was never touched" "$before_change" "$(pb_change)"
    ;;
2|2b|2c)
    case "$scenario" in
        2)  echo "2. a dictation that lands through a ⌘V (browser text area)" ;;
        2b) echo "2b. a dictation with no text box on a web page (Chrome)" ;;
        2c) echo "2c. a web page that reads every paste, with no text box (Chrome)" ;;
    esac
    if [ ! -x "$CHROME" ]; then skipped "dictating into a web page" "Google Chrome is not installed"; echo; continue; fi
    reset_clipboard
    case "$scenario" in
    2)
        # The text area fills the page and the trigger clicks inside it: a
        # middle click beside it would take the focus off it (see trigger.swift).
        open_page field <<'HTML'
<!doctype html><title>Dictify test: field</title>
<body style="font:14px -apple-system;padding:40px">
<textarea autofocus style="font-size:14px;width:100%;height:70vh;box-sizing:border-box"></textarea>
</body>
HTML
        dictate "$SENTENCE" "$(chrome_window | cut -d' ' -f1,2)"
        wait_for_end
        field=$("$TOOLS/axfield")
        note "focused: $field"
        ok "the dictation reached the web text area" contains "$field" "text=.*$KEYWORD"
        sleep 1
        expect "the user's clipboard was put back" "$SENTINEL" "$(pb_text)"
        verdicts
        ;;
    2b)
        # The page itself has focus (AXWebArea). Chrome gives no reliable focus
        # to accessibility, so only the clipboard can tell that nothing took the
        # paste. This is how dictations were lost on YouTube and ChatGPT in 1.33.
        open_page page <<'HTML'
<!doctype html><title>Dictify test: page</title>
<body style="font:14px -apple-system;padding:40px"><p>Nothing here takes text.</p></body>
HTML
        dictate "$SENTENCE" "$(chrome_window | cut -d' ' -f1,2)"
        wait_for_end
        note "focused: $("$TOOLS/axfield")"
        verdicts
        ok "the dictation was parked" logged "Dictation parked on the clipboard"
        note "clipboard: \"$(pb_text)\""
        ok "⌘V would paste the dictation" contains "$(pb_text)" "$KEYWORD"
        ;;
    2c)
        # Some pages (ChatGPT, for pasted files) listen for paste on the whole
        # document. Such a page reads the clipboard without inserting anything,
        # so the clipboard alone would call this a paste that landed. Reported,
        # not judged: it records what Chrome does so the limit is known.
        open_page listener <<'HTML'
<!doctype html><title>Dictify test: listener</title>
<body style="font:14px -apple-system;padding:40px"><p id="out">No paste yet.</p>
<script>
document.addEventListener('paste', e => {
  const text = e.clipboardData.getData('text/plain');
  document.title = 'pasted ' + text.length;
  document.getElementById('out').textContent = 'The page read ' + text.length + ' characters.';
});
</script></body>
HTML
        dictate "$SENTENCE" "$(chrome_window | cut -d' ' -f1,2)"
        wait_for_end
        note "page title: $(chrome_window | cut -d' ' -f3-)"
        verdicts
        note "clipboard: \"$(pb_text)\""
        ;;
    esac
    ;;
3)
    # A terminal is never probed (its scrollback may hold secrets), so the paste
    # verifier cannot see the text land. The clipboard must still be held long
    # enough for the terminal to read it: restored too early, the terminal
    # pastes the user's old clipboard instead of the dictation.
    echo "3. a dictation that lands through a ⌘V (Terminal)"
    reset_clipboard
    open_terminal
    dictate "$SENTENCE" pointer
    wait_for_end
    received=$(osascript -e "tell application \"Terminal\" to get contents of selected tab of window id $TERM_WINDOW" 2>/dev/null \
        | sed '/^[[:space:]]*$/d' | tr '\n' ' ')
    note "terminal: \"$received\""
    ok "the dictation reached the terminal" contains "$received" "$KEYWORD"
    ok "the terminal did not get the user's old clipboard" not contains "$received" "$SENTINEL"
    expect "the user's clipboard was put back" "$SENTINEL" "$(pb_text)"
    verdicts
    ;;
4)
    echo "4. a dictation with nothing focused to take it (Finder)"
    dictate_nowhere
    parked_text=$(pb_text)
    note "clipboard: \"$parked_text\""
    note "focused: $("$TOOLS/axfield")"
    verdicts
    # Either path proves it: Finder's file list takes the accessibility write
    # and shows nothing (unconfirmed, parked without a ⌘V), or the ⌘V is seen
    # to go nowhere.
    ok "the dictation was seen not to reach a field" logged "Clipboard paste missed|Accessibility insert unconfirmed"
    ok "the dictation was parked" logged "Dictation parked on the clipboard"
    ok "⌘V would paste the dictation" contains "$parked_text" "$KEYWORD"
    expect "it is marked concealed, so clipboard managers skip it" yes "$(pb_concealed)"
    ;;
5)
    echo "5. the park expires after ${PARK_SECONDS}s"
    [ "${PARKED_AT:-}" ] || dictate_nowhere
    note "waiting for the park to expire"
    sleep $(( 60 - (SECONDS - PARKED_AT) > 0 ? 60 - (SECONDS - PARKED_AT) : 0 ))
    ok "the dictation is still there a minute in" contains "$(pb_text)" "$KEYWORD"
    ok "the expiry was logged" wait_for_log "$MARK" "Parked dictation expired" $(( PARK_SECONDS - 30 ))
    sleep 1
    expect "the user's own clipboard comes back" "$SENTINEL" "$(pb_text)"
    ;;
esac
echo
done
finish
