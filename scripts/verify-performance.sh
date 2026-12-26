#!/bin/bash
# Measures end to end what Dictify costs and how long it makes the user wait,
# and fails when a number is over its limit. Written before the fixes, to show
# the problems on the old code and their absence on the new.
#
#   idle       the user opens Dictify, closes the window, and dictates. After
#              that the app has nothing to do and must use next to no CPU,
#              with the window closed and with it open on Home. (The reported
#              case: 16% of a core for hours, with no window on screen.) The
#              value varies a lot between runs (3 to 13% on 1.38, after 5
#              dictations). DICTATIONS=20 also measures after every fifth one,
#              in 4 to 5 minutes
#   recording  the levels and the timer change 20 times a second, but only the
#              indicator shows them. A dictation must not make the main window
#              draw as often, neither closed nor open on Home
#   paste      an app that does not take text through Accessibility gets it
#              with ⌘V. From the second dictation on, Dictify knows that, does
#              not ask again, and pastes sooner
#   hang       the app dictated into does not answer for 4 s. Dictify still
#              reacts to its key in that time, and the text lands once.
#              HANG_SECONDS=12 is longer than Dictify waits for the app
#   cold       (only when named, takes over 10 minutes) the first dictation
#              after a long pause is transcribed about as fast as the next one.
#              COLD_WAIT=<seconds> sets the pause
#
# How this test could go wrong, and what it does about it:
#   - Another app comes to the front during a dictation and gets the words, and
#     the numbers are of something else. This happened. See guard below.
#   - The dictations do not land, so there are no new entries in History and
#     nothing to redraw. Counted, and a check of its own ("the scenario is real").
#   - The window is not in the state the measurement is named after. Checked
#     right before each measurement.
#   - The CPU is still busy with the last dictation, or the correction watch is
#     still reading the text field. The field is closed and the measurement
#     starts 3 s later; cpu.csv has each second, so a burst can be told from a
#     steady load.
#   - The number is a decaying average (ps, Activity Monitor). It is not: see
#     fixtures/performance/cpuuse.swift.
#   - An empty History draws less than a real one. The app starts with 500
#     entries and a year of activity.
#   - Some utilities quit a Dock app when its last window closes, which looks
#     like a crash. The app runs without a Dock icon.
#   - The app ends during the run, and the CPU reads 0. The script stops then.
#   - The Debug build is slower than Release. The limits leave room for it; do
#     not read the numbers as those of the released app.
#   - One slow paste decides the result. The median of three counts.
#
# Needs: the Debug build, an unlocked screen, Parakeet V2 downloaded in the
# Debug app, "Dictify Debug" allowed Microphone and Accessibility access, and
# Accessibility access for the terminal. Leave the Mac alone while it runs.
#
# Usage: scripts/verify-performance.sh [idle] [recording] [paste] [hang] [cold]
#
# Output, kept for each run in build-debug/performance/<time>-<commit>/:
#   report.txt     the checks and the measured values
#   cpu.csv        CPU, wakeups and memory for each second of each measurement
#   app.log        the app's own log of the run
#   window-*.png   the main window after it was closed and opened again, and
#                  during a dictation
#   stacks-*.txt   what the app was doing right after each CPU measurement
#   picky-*.txt    when the test's text area was asked, and pasted into
# build-debug/performance/results.csv gets one line for each value of each run,
# to compare runs before and after a change.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

IDLE_LIMIT=1.0          # percent of one core
RECORDING_LIMIT=15.0    # the audio and the indicator alone take 9 to 12; 1.38 took 21 to 46
DICTATIONS="${DICTATIONS:-5}"
PASTE_LIMIT=90          # ms from the transcript to the ⌘V
HANG_SECONDS="${HANG_SECONDS:-4}"
KEY_LIMIT=500           # ms from the press to Dictify's reaction
COLD_WAIT="${COLD_WAIT:-600}"
COLD_LIMIT=1.5          # times as long as the next dictation

SENTENCES=("The quarterly report is ready" "We can meet on Thursday" "Please book the small room"
           "The new build works well" "Send the notes to the team")
LONG="The quarterly report is ready for review, and the team can read it before the meeting on Thursday. After that we will decide what to do next."

[ $# -gt 0 ] || set -- idle recording paste hang
choose_scenarios "idle recording paste hang cold" "$@"
begin performance
build_tools shared/axui performance/cpuuse performance/pickyfield performance/frontguard
give_model parakeet-tdt-0.6b-v2

RUNS="$PWD/build-debug/performance"
RUN="$RUNS/$(date '+%Y%m%d-%H%M%S')-$(git rev-parse --short HEAD)$(git diff --quiet HEAD -- Dictify Packages Vendor Dictify.xcodeproj || echo -changed)"
mkdir -p "$RUN"
[ -f "$RUNS/results.csv" ] || echo "run,scenario,value,unit,limit,result" >"$RUNS/results.csv"
at_end keep_run
keep_run() {
    sleep 0.3    # for the last lines of the report
    cp "$WORK"/{report.txt,cpu.csv,app.log} "$WORK"/{stacks,picky}-*.txt "$WORK"/window-*.png "$RUN/" 2>/dev/null
    echo "Kept: $RUN"
}
take_over
borrow_clipboard
at_end unguard

# ------------------------------------------------------------------ helpers

# within <name> <value> <limit> <unit>: passes when the value is at most the
# limit. The value goes to results.csv either way.
within() {
    local good=0
    app_runs
    [[ "$2" =~ ^-?[0-9.]+$ ]] && awk "BEGIN { exit !($2 <= $3) }" && good=1
    check "$1: ${2:-nothing measured} $4 (limit $3)" "$good"
    printf '%s,"%s",%s,%s,%s,%s\n' "$(basename "$RUN")" "$1" "$2" "$4" "$3" "$([ "$good" = 1 ] && echo pass || echo fail)" >>"$RUNS/results.csv"
}

# Without a Dock icon, as some utilities quit a Dock app when its last window
# closes, and the measurement is of the app that stays.
start() {
    start_app -showInDock '<false/>' "$@"
    app_runs
}
app_runs() { kill -0 "$APP_PID" 2>/dev/null || die "the Debug app is gone - see $WORK/app.log and app.out"; }

# guard ... unguard: around every dictation. When the test's window is no longer
# in front, the words would go to the app that is, so the Debug app is killed
# before it can insert them, and the run ends.
GUARD_PID=""
guard() {
    "$TOOLS/frontguard" "$TARGET" "$APP_PID" >"$WORK/lost-to.txt" &
    GUARD_PID=$!; disown "$GUARD_PID"
}
unguard() {
    stop "$GUARD_PID"; GUARD_PID=""
    [ -s "$WORK/lost-to.txt" ] || return 0
    local by; by=$(cat "$WORK/lost-to.txt"); rm "$WORK/lost-to.txt"
    die "$by came to the front during a dictation. The Debug app was stopped, so no text went there - leave the Mac alone while the run is going"
}
# One dictation from the key press to the text, under guard.
dictate_and_wait() { guard; dictate "$1"; wait_for_end 20; unguard; app_runs; }

ax() { "$TOOLS/axui" "$@" 2>/dev/null; }
windows() { ax windows "$APP_NAME"; }
settle_windows() { for _ in $(seq 1 50); do [ "$(windows)" = "$1" ] && return 0; sleep 0.2; done; return 1; }
open_window() {
    [ "$(windows)" = 1 ] || ax menu "$APP_NAME" "Open Dictify"
    settle_windows 1 || die "the main window did not open"
    ax texts "$APP_NAME" | grep -qx "Recent" || die "the main window is not on Home"
}
close_window() { [ "$(windows)" = 0 ] || ax close "$APP_NAME"; settle_windows 0; app_runs; [ "$(windows)" = 0 ] || die "the main window did not close"; }

# 500 entries from 2 days ago and older, and a year of activity.
seed_history() {
    python3 -I - "$DATA" <<'PY'
import datetime as d, json, sys, uuid
now, zone = d.datetime.now(d.timezone.utc), "%Y-%m-%dT%H:%M:%SZ"
entries, days = [], {}
for i in range(500):
    at = now - d.timedelta(days=2, hours=i * 17)
    text = f"Entry {i}. The team can read the report before the meeting, and we decide after that."
    entries.append(dict(id=str(uuid.uuid4()).upper(), rawText="um " + text, refinedText=text, date=at.strftime(zone), durationSeconds=6, edited=False))
    day = at.strftime("%Y-%m-%d"); days[day] = days.get(day, 0) + 1
json.dump(entries, open(sys.argv[1] + "/history.json", "w"))
json.dump(dict(version=1, totalWords=8000, totalSpeakingSeconds=3000, totalDictations=500, dayCounts=days,
               hourCounts=[20] * 24, weekdayCounts=[0] + [70] * 7), open(sys.argv[1] + "/stats.json", "w"))
PY
}

# cpu <label> <seconds>: the app's average CPU use, in percent of one core.
cpu() { "$TOOLS/cpuuse" "$APP_PID" "$2" "$WORK/cpu.csv" "$1"; }

# Milliseconds between two times in the log's format.
between() { python3 -I -c 'import sys,datetime as d; a,b=(d.datetime.strptime(x,"%Y-%m-%d %H:%M:%S.%f") for x in sys.argv[1:3]); print(round((b-a).total_seconds()*1000))' "$1" "$2" 2>/dev/null; }
log_time() { log_since "$MARK" | grep -m1 -E -- "$1" | cut -c1-23; }
stamp()    { python3 -I -c 'import datetime as d; print(d.datetime.now().strftime("%Y-%m-%d %H:%M:%S.%f")[:23])'; }

open_picky() {  # refuse | hang <seconds>
    stop "$FIELD_PID"
    PICKY="$WORK/picky-$1.txt"
    "$TOOLS/pickyfield" "$@" >"$PICKY" 2>/dev/null &
    FIELD_PID=$!; disown "$FIELD_PID"
    TARGET=pickyfield
    for _ in $(seq 1 40); do
        sleep 0.25
        # shellcheck disable=SC2086
        case "$("$TOOLS/windowat" $FIELD_POINT)" in pickyfield*) [ "$(frontmost)" = pickyfield ] && return ;; esac
    done
    blocked "the test's window is not in front"
}

# ---------------------------------------------------------------- scenarios

# Speaks while the app is measured, for a trigger that is held down.
speak_and_measure() {
    speak "$LONG" & local voice=$!
    sleep 1; cpu "$RECORDING" 6 >"$WORK/recording.txt"
    sample "$APP_PID" 1 -file "$WORK/stacks-$RECORDING.txt" >/dev/null 2>&1
    if [ "$(windows)" = 1 ]; then
        id=$(ax windowid "$APP_NAME")
        for i in 1 2 3; do screencapture -x -o -l "$id" "$WORK/window-recording-$i.png"; done
    fi
    wait "$voice"
}
record() {  # $1 = label
    RECORDING="$1"; : >"$WORK/recording.txt"
    open_field area
    guard
    hold_while "$FIELD_POINT" "" speak_and_measure
    wait_for_end 20
    unguard
    ok "the dictation landed (the scenario is real)" logged "insert landed"
    USED=$(cat "$WORK/recording.txt")
}

for scenario in $SCENARIOS; do
case "$scenario" in
idle)
    echo "idle: nothing to do after some dictations"
    seed_history
    start
    open_window; frame=$(ax frame "$APP_NAME"); close_window
    before=$(history_ids)
    open_field area
    for (( i=1; i<=DICTATIONS; i++ )); do
        dictate_and_wait "${SENTENCES[$((i % ${#SENTENCES[@]}))]}"
        [ $((i % 5)) = 0 ] && [ "$i" -lt "$DICTATIONS" ] || continue
        # The correction watch reads the text field for as long as it has focus.
        stop "$FIELD_PID"; sleep 3
        note "after $i dictations: $(cpu "after-$i-dictations" 5) % CPU"
        open_field area
    done
    stop "$FIELD_PID"; FIELD_PID=""
    read_history "$before"
    expect "the dictations are in History (the scenario is real)" "$DICTATIONS" "$NEW"
    sleep 3
    expect "the window is closed" 0 "$(windows)"
    used=$(cpu idle-window-closed 12)
    sample "$APP_PID" 2 -file "$WORK/stacks-idle-window-closed.txt" >/dev/null 2>&1
    within "idle, window closed" "$used" "$IDLE_LIMIT" "% CPU"
    open_window; sleep 3
    expect "the window opens again with the same place and size" "$frame" "$(ax frame "$APP_NAME")"
    id=$(ax windowid "$APP_NAME") && screencapture -x -o -l "$id" "$WORK/window-reopened.png"
    ax texts "$APP_NAME" | grep -E "ago$|^Just now$|^[0-9]+ (sec|min)" | head -5 | sed 's/^/        time on Home: /'
    used=$(cpu idle-window-open 8)
    sample "$APP_PID" 2 -file "$WORK/stacks-idle-window-open.txt" >/dev/null 2>&1
    within "idle, window open on Home" "$used" "$IDLE_LIMIT" "% CPU"
    ;;
recording)
    echo "recording: a dictation does not redraw the main window"
    seed_history
    start
    open_window; record recording-window-open
    within "recording, window open on Home" "$USED" "$RECORDING_LIMIT" "% CPU"
    close_window; record recording-window-closed
    expect "the window is closed" 0 "$(windows)"
    within "recording, window closed" "$USED" "$RECORDING_LIMIT" "% CPU"
    ;;
paste)
    echo "paste: an app that does not take text through Accessibility"
    start
    open_picky refuse
    waits=()
    for i in 1 2 3 4; do
        lines=$(wc -l <"$PICKY")
        dictate_and_wait "${SENTENCES[$i]}"
        new=$(tail -n +"$((lines + 1))" "$PICKY")
        from=$(log_time "Transcribed with"); to=$(grep -m1 pasted <<<"$new" | cut -c1-23)
        waited=$(between "$from" "$to")
        asked=$(grep -c asked <<<"$new")
        note "dictation $i: transcript $from, pasted ${to:-never}, ${waited:-?} ms, asked through Accessibility $asked time(s)"
        [ "$i" = 1 ] || { waits+=("${waited:-9999}"); [ "$asked" = 0 ] || again=1; }
    done
    expect "all four dictations were pasted (the scenario is real)" 4 "$(grep -c pasted "$PICKY")"
    check "Dictify does not ask again once the app has refused" "$([ -z "${again:-}" ] && echo 1 || echo 0)"
    within "paste, transcript to ⌘V, median of 3" "$(printf '%s\n' "${waits[@]}" | sort -n | sed -n 2p)" "$PASTE_LIMIT" ms
    ;;
hang)
    echo "hang: the app dictated into does not answer for $HANG_SECONDS s"
    start
    open_picky hang "$HANG_SECONDS"
    guard
    dictate "${SENTENCES[0]}"
    for _ in $(seq 1 100); do [ -s "$PICKY" ] && break; sleep 0.1; done
    ok "the app was asked for the text and hangs (the scenario is real)" grep -q asked "$PICKY"
    MARK=$(log_mark)
    pressed=$(stamp)
    # shellcheck disable=SC2086
    "$TOOLS/trigger" 0.05 $FIELD_POINT
    wait_for_log "$MARK" "Trigger pressed" "$((HANG_SECONDS + 6))"
    seen=$(log_time "Trigger pressed")
    note "app asked $(cut -c12-23 "$PICKY" | head -1), key pressed ${pressed#* }, Dictify saw it ${seen#* }"
    within "hang, key press to reaction" "$(between "$pressed" "$seen")" "$KEY_LIMIT" ms
    sleep "$HANG_SECONDS"
    unguard
    text=$(field_text)
    note "in the field: ${text:-nothing}"
    expect "the dictation is in the field once" 1 "$(grep -oi quarterly <<<"$text" | wc -l | tr -d ' ')"
    ;;
cold)
    echo "cold: the first dictation after $COLD_WAIT s"
    refine='<false/>'; [ "$(defaults read "$DOMAIN" dictify.hasAPIKey 2>/dev/null)" = 1 ] && refine='<true/>'
    start -refinementEnabled "$refine"
    took=()
    for i in warm-up first second; do
        [ "$i" = first ] && { stop "$FIELD_PID"; sleep "$COLD_WAIT"; }
        [ "$i" = second ] || open_field area
        dictate_and_wait "$LONG"
        ms=$(log_line "Transcribed with .* in [0-9]+ms" | grep -oE "[0-9]+ms" | tr -d ms)
        note "$i: transcribed in ${ms:-?} ms, Groq answered in $(log_line "completions → 200 in [0-9]+ms" | grep -oE "[0-9]+ms" || echo "- (not used)")"
        took+=("${ms:-0}")
    done
    within "cold, transcription, first over second" "$(awk "BEGIN { printf \"%.2f\", ${took[1]} / (${took[2]} ? ${took[2]} : 0.001) }")" "$COLD_LIMIT" times
    ;;
esac
echo
done
finish
