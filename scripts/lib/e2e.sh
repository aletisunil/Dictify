# The code that the verify-*.sh scripts share. Source it, do not run it.
#
#   set -uo pipefail
#   cd "$(dirname "$0")/.." || exit 1
#   . scripts/lib/e2e.sh
#   choose_scenarios "1 2 3" "$@"      which scenarios to run, all by default
#   begin my-check                     checks the build and the screen
#   build_tools shared/trigger ...     compiles fixtures into $TOOLS
#   take_over                          the Mac is the test's from here on
#   start_app -refinementEnabled '<true/>'
#   open_field && dictate "Some words" && wait_for_end
#   ok "the words landed" contains "$(field_text)" "words"
#   finish
#
# What it promises, whatever happens in between:
#   - It never types into, clicks in or closes a window of yours. A dictation
#     goes only into the test's own window or an app the script put in front,
#     and the run stops when that window is not in front, is covered, or
#     already holds text.
#   - The app gets its settings as launch arguments and keeps its data in
#     $DATA, so your Debug settings, History and models stay as they are.
#   - The installed Dictify is started again, and the volume is put back.
#
# Dictations are spoken straight into a virtual audio device that Dictify
# listens to (the one Microsoft Teams installs, or BlackHole), so neither noise
# in the room nor the volume matters. Without one, or with E2E_VOICE=speakers,
# they go through the speakers and the microphone and need a quiet room.

APP="${DICTIFY_APP:-build-debug/Build/Products/Debug/Dictify Debug.app}"
case "$APP" in /*) ;; *) APP="$PWD/$APP" ;; esac
APP_NAME="Dictify Debug"
DOMAIN="com.dictify.app.debug"
MODELS="${DICTIFY_MODELS:-$HOME/Library/Application Support/Dictify-Debug/SpeechModels}"
TOOLS="$PWD/build-debug/e2e-tools"
FIELD_POINT="270 172"     # on the text of shared/textfield.swift

pass=0 fail=0 skip=0
WORK="" DATA=""
APP_PID="" FIELD_PID="" STREAM_PID=""
VOICE_DEVICE="" VOICE_UID="" VOLUME_WAS=""
TARGET=""                 # the app a dictation is meant for
MARK=0                    # where the current dictation starts in the app's log
TOOK_OVER=0 RELAUNCH=0
HOOKS=()

# ------------------------------------------------------------------ results

check()   { if [ "$2" = 1 ]; then printf '  PASS  %s\n' "$1"; pass=$((pass+1));
            else printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); fi; }
# ok <name> <command...>: passes when the command succeeds.
ok()      { local name="$1"; shift; if "$@" >/dev/null 2>&1; then check "$name" 1; else check "$name" 0; fi; }
expect()  { if [ "$2" = "$3" ]; then check "$1" 1; else check "$1 (expected \"$2\", got \"$3\")" 0; fi; }
skipped() { printf '  SKIP  %s (%s)\n' "$1" "$2"; skip=$((skip+1)); }
note()    { printf '        %s\n' "$1"; }
die()     { printf 'ABORT: %b\n' "$1" >&2; exit 2; }
not()      { ! "$@"; }
contains() { printf '%s' "$1" | grep -qi -- "$2"; }

finish() {
    if [ "$fail" -gt 0 ]; then echo "FAIL - $fail of $((pass + fail)) checks failed, $skip skipped"
    elif [ "$pass" -eq 0 ]; then echo "NOTHING CHECKED - $skip skipped"
    else echo "PASS - $pass checks, $skip skipped"; fi
    echo "Report: $WORK/report.txt"
    [ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
    exit
}

# -------------------------------------------------------------------- setup

# Sets SCENARIOS from the arguments. First of all, so that a wrong name costs
# nothing.
choose_scenarios() {
    local all="$1" one; shift
    for one in "$@"; do
        case " $all " in *" $one "*) ;; *) die "unknown scenario $one - choose from: $all" ;; esac
    done
    SCENARIOS="${*:-$all}"
}

begin() {  # $1 = name of the check, also of its folder in $TMPDIR
    scripts/build-debug.sh --check "$APP" || exit 2
    ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | grep -q true && die "the screen is locked"
    WORK="${TMPDIR:-/tmp}"; WORK="${WORK%/}/dictify-$1"; DATA="$WORK/data"
    rm -rf "$WORK"; mkdir -p "$DATA" || die "cannot make $WORK"
    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
    exec > >(tee "$WORK/report.txt") 2>&1
    echo "verify-$1, $(date '+%Y-%m-%d %H:%M'), commit $(git rev-parse --short HEAD)$(git diff --quiet HEAD || echo ' with uncommitted changes')"
    echo "App: $APP"
    echo
}

# Compiles scripts/fixtures/<name>.swift to $TOOLS, unless that is done.
build_tools() {
    local tool source binary pids=() pid failed=0
    mkdir -p "$TOOLS"
    for tool in "$@"; do
        source="scripts/fixtures/$tool.swift" binary="$TOOLS/$(basename "$tool")"
        [ -f "$source" ] || die "no fixture $source"
        [ "$binary" -nt "$source" ] && continue
        # Moved into place, so that a second run never meets half a file.
        { xcrun swiftc -O "$source" -o "$binary.$$" 2>"$WORK/$(basename "$tool")-build.txt" && mv "$binary.$$" "$binary"; } &
        pids+=($!)
    done
    for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || failed=1; done
    [ "$failed" = 0 ] || { cat "$WORK"/*-build.txt; die "could not build the fixtures"; }
}

# The installed Dictify answers the same trigger, so it is quit for the run.
take_over() {
    build_tools shared/trigger shared/axfield shared/windowat shared/textfield
    TOOK_OVER=1
    if pgrep -f "/Applications/Dictify.app/Contents/MacOS/Dictify" >/dev/null; then
        RELAUNCH=1
        osascript -e 'tell application "Dictify" to quit' >/dev/null 2>&1
        for _ in $(seq 1 50); do pgrep -f "/Applications/Dictify.app/Contents/MacOS/Dictify" >/dev/null || break; sleep 0.1; done
    fi
    stop_app
    choose_voice
    # A stream and not `log show`, which takes a second for each look and would
    # miss the indicator's error, up for three seconds. It has to be reading
    # before the app starts: the first line it writes says so.
    /usr/bin/log stream --level default --style compact \
        --predicate "subsystem == \"com.dictify.app\" AND process == \"$APP_NAME\"" >"$WORK/app.log" 2>/dev/null &
    STREAM_PID=$!; disown "$STREAM_PID"
    for _ in $(seq 1 100); do [ -s "$WORK/app.log" ] && break; sleep 0.1; done
    [ -s "$WORK/app.log" ] || die "macOS did not start the log stream"
    sleep 0.5
}

choose_voice() {
    local known; known=$(say -a '?')
    if [ "${E2E_VOICE:-}" = speakers ]; then use_speakers
    elif contains "$known" "Microsoft Teams Audio"; then VOICE_DEVICE="Microsoft Teams Audio" VOICE_UID="MSLoopbackDriverDevice_UID"
    elif contains "$known" "BlackHole 2ch"; then VOICE_DEVICE="BlackHole 2ch" VOICE_UID="BlackHole2ch_UID"
    else note "no virtual audio device: using the speakers and the microphone"; use_speakers; fi
}
use_speakers() {
    VOICE_DEVICE="" VOICE_UID=""
    [ -n "$VOLUME_WAS" ] || VOLUME_WAS=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null)
    osascript -e 'set volume output volume 55' >/dev/null 2>&1
}

# Puts the user's own clipboard back at the end, every item and type of it.
borrow_clipboard() {
    build_tools shared/pbstate
    "$TOOLS/pbstate" --save "$WORK/user-clipboard.plist" >/dev/null || die "could not save the clipboard"
    at_end '"$TOOLS/pbstate" --load "$WORK/user-clipboard.plist" >/dev/null; rm -f "$WORK/user-clipboard.plist"'
}

need_api_key() {
    [ "$(defaults read "$DOMAIN" dictify.hasAPIKey 2>/dev/null)" = 1 ] || die "no Groq API key in the Debug app - add one there first"
}

# at_end <command>: runs when the script ends, however it ends. Last in, first out.
at_end() { HOOKS+=("$1"); }

stop() {  # $1 = process number
    [ -n "$1" ] || return 0
    kill "$1" 2>/dev/null || return 0
    for _ in $(seq 1 30); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done
    kill -9 "$1" 2>/dev/null
}

cleanup() {
    local i
    for (( i=${#HOOKS[@]}-1; i>=0; i-- )); do eval "${HOOKS[$i]}"; done
    stop "$FIELD_PID"
    if [ "$TOOK_OVER" = 1 ]; then
        stop_app
        stop "$STREAM_PID"
        [ -n "$VOLUME_WAS" ] && osascript -e "set volume output volume $VOLUME_WAS" >/dev/null 2>&1
        [ "$RELAUNCH" = 1 ] && open -a /Applications/Dictify.app
    fi
    # History and the training samples stay as evidence. The models are copies.
    [ -n "$DATA" ] && rm -rf "$DATA/SpeechModels"
}

# ------------------------------------------------------------------ the app

has_model()  { [ -d "$MODELS/$1/Encoder.mlmodelc" ]; }
# Puts a copy of a downloaded speech model in the test's data folder. On APFS
# the copy takes no time and no space.
give_model() {
    has_model "$1" || die "$1 is not downloaded - download it on the Debug app's Speech Models page first"
    [ -d "$DATA/SpeechModels/$1" ] && return
    mkdir -p "$DATA/SpeechModels"
    cp -Rc "$MODELS/$1" "$DATA/SpeechModels/" || die "could not copy the model $1"
}

stop_app() {
    stop "$APP_PID"; APP_PID=""
    pkill -f "MacOS/$APP_NAME" 2>/dev/null
    for _ in $(seq 1 30); do pgrep -f "MacOS/$APP_NAME" >/dev/null || return 0; sleep 0.1; done
}

# Makes a copy of the app under another name and bundle identifier: a separate
# app to macOS, with its own settings and no permissions.
renamed_copy() {  # $1 = path of the copy, $2 = its bundle identifier
    local name; name=$(basename "$1" .app)
    mkdir -p "$(dirname "$1")"
    cp -Rc "$APP" "$1" && mv "$1/Contents/MacOS/$APP_NAME" "$1/Contents/MacOS/$name" || die "could not copy the app"
    for key in CFBundleExecutable CFBundleName CFBundleDisplayName; do
        plutil -replace "$key" -string "$name" "$1/Contents/Info.plist"
    done
    plutil -replace CFBundleIdentifier -string "$2" "$1/Contents/Info.plist"
    # A Debug build also looks for its libraries in the build folder. If that is
    # in Documents, macOS would ask whether the copy may read Documents.
    install_name_tool -delete_rpath "$(dirname "$APP")/PackageFrameworks" "$1/Contents/MacOS/$name" 2>/dev/null
    codesign --force --sign - "$1" 2>/dev/null || die "could not sign the copy"
}
forget_copy() {
    defaults delete "$2" >/dev/null 2>&1
    tccutil reset All "$2" >/dev/null 2>&1
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$1" 2>/dev/null
    rm -rf "$1"
}

# start_app [-<setting> <value>]...: starts the app with these settings, and
# plain ones for the rest: Parakeet V2, no refinement, no training mode.
#
# Values are property lists: a bare NO would arrive as a string and be ignored.
# Launched straight, not through open(1), which can start a stale copy. The app
# then answers to macOS for its privacy as part of whatever started this shell,
# and where that has no Bluetooth usage text, the VoiceStick would end the app
# at launch - so the stick is off.
start_app() {
    local plain=(
        -hasCompletedOnboarding '<true/>' -middleMouseEnabled '<true/>'
        -transcriptionProvider parakeet-tdt-0.6b-v2 -selectedInputDeviceUID "$VOICE_UID"
        -refinementEnabled '<false/>' -trainingDataCollectionEnabled '<false/>'
        -stickEnabled '<false/>' -SUEnableAutomaticChecks '<false/>'
        -debugDataDirectory "$DATA"
    )
    local arguments=("$@") i model="" start
    # A setting given twice would leave it to macOS which one counts.
    for (( i=0; i<${#plain[@]}; i+=2 )); do
        case " $* " in *" ${plain[$i]} "*) ;; *) arguments+=("${plain[$i]}" "${plain[$((i+1))]}") ;; esac
    done
    for (( i=0; i<${#arguments[@]}; i+=2 )); do
        [ "${arguments[$i]}" = -transcriptionProvider ] && model="${arguments[$((i+1))]}"
    done
    stop_app
    start=$(log_mark)
    "$APP/Contents/MacOS/$APP_NAME" "${arguments[@]}" >>"$WORK/app.out" 2>&1 &
    APP_PID=$!; disown "$APP_PID"
    # Without microphone AND accessibility the app never starts its key
    # monitors, and every dictation would time out with nothing to show for it.
    if ! wait_for_log "$start" "Key monitors registered" 15; then
        kill -0 "$APP_PID" 2>/dev/null || { tail -20 "$WORK/app.out"; die "the Debug app did not stay up"; }
        die "the Debug build did not start its key monitors - give \"$APP_NAME\" Microphone and Accessibility access in System Settings > Privacy & Security"
    fi
    if [ -d "$DATA/SpeechModels/$model" ]; then
        wait_for_log "$start" "Speech model loaded: $model" 60 || die "the speech model $model did not load"
    fi
    APP_MARK=$start
    sleep 1
}

# -------------------------------------------------------------- the app's log

log_mark()  { stat -f %z "$WORK/app.log"; }
log_since() { tail -c +"$(( $1 + 1 ))" "$WORK/app.log"; }          # $1 = mark
logged()    { log_since "$MARK" | grep -qE -- "$1"; }               # in this dictation
log_line()  { log_since "$MARK" | grep -oE -- "$1" | tail -1; }

wait_for_log() {  # $1 = mark, $2 = regex, $3 = seconds
    local end=$(( SECONDS + $3 ))
    while :; do
        log_since "$1" | grep -qE -- "$2" && return 0
        [ "$SECONDS" -ge "$end" ] && return 1
        sleep 0.1
    done
}

trace() {  # what the app did in this dictation, one line for each step
    log_since "$MARK" | grep -E "${1:-Trigger pressed|Recorded|Captured|Transcri|Refinement|Tap ignored|cancelled|rror state|insert (landed|unconfirmed)|Clipboard paste|parked}" \
        | sed -E 's/^[0-9-]+ ([0-9:.]+)[^]]*\] /\1 /' | head -16 | sed 's/^/        /'
}

# -------------------------------------------------------------- a dictation

frontmost() { osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null; }

# Opens a fresh, empty window for text: field, area or secure.
open_field() {
    stop "$FIELD_PID"; pkill -x textfield 2>/dev/null
    "$TOOLS/textfield" "${1:-field}" >/dev/null 2>&1 &
    FIELD_PID=$!; disown "$FIELD_PID"
    TARGET=textfield
    local under="" front=""
    for _ in $(seq 1 40); do
        sleep 0.25
        # shellcheck disable=SC2086 # "x y" splits into two arguments on purpose
        under=$("$TOOLS/windowat" $FIELD_POINT); front=$(frontmost)
        case "$under" in textfield*) [ "$front" = textfield ] && break ;; esac
    done
    uncovered
    [ "$front" = textfield ] || blocked "the test's window is not in front (found: $front)"
    [ -z "$(field_text)" ] || blocked "the new text field is not empty"
}
# Stops when another window is over the test's text: it would take the click.
uncovered() {
    # shellcheck disable=SC2086
    local under; under=$("$TOOLS/windowat" $FIELD_POINT)
    case "$under" in textfield*) ;; *) blocked "the click point is covered by: $under" ;; esac
}
blocked() {
    screencapture -x "$WORK/blocked.png"
    die "$1 - leave the Mac alone while the run is going, see $WORK/blocked.png"
}

# Puts another app in front, as the one the next dictation is meant for.
focus_app() {
    TARGET="$1"
    for _ in $(seq 1 10); do
        osascript -e "tell application \"$1\" to activate" >/dev/null 2>&1
        sleep 0.8
        [ "$(frontmost)" = "$1" ] && return 0
    done
    die "$1 would not come to the front"
}

field_text() { "$TOOLS/axfield" | sed -n 's/.* text=//p'; }

speak() { say -r 180 ${VOICE_DEVICE:+-a "$VOICE_DEVICE"} "$1"; }

# dictate <text> [<x y>] [<tap seconds>]: holds the trigger while the text is
# spoken. The click goes to the test's text unless a point is given; "pointer"
# leaves it where the mouse is. A tap is a second, short press right after.
dictate() { hold_while "${2:-$FIELD_POINT}" "${3:-}" speak "$1"; }

# hold_while <x y> <tap seconds> <command...>: holds the trigger for as long as
# the command takes and $HOLD_AFTER seconds more (0.6). Never for a fixed time:
# `say` can take three seconds to start, and the words would come too late.
hold_while() {
    local point="$1" tap="$2" front; shift 2
    front=$(frontmost)
    [ "$front" = "$TARGET" ] || blocked "expected $TARGET in front, found ${front:-nothing}"
    [ "$point" = pointer ] && point=""
    MARK=$(log_mark)
    # The trigger lets go when its input closes: also when the script is stopped.
    # shellcheck disable=SC2086 # "x y" splits into two arguments on purpose
    { sleep 0.9; "$@" >/dev/null; sleep "${HOLD_AFTER:-0.6}"; } | "$TOOLS/trigger" - $point $tap
}

# Waits for the dictation to land, or to end some other way.
wait_for_end() {  # $1 = seconds
    wait_for_log "$MARK" "insert (landed|unconfirmed)|Clipboard paste (landed|unknown|missed)|parked on|cancelled by user|rror state|found no words" "${1:-30}" \
        || { note "the dictation did not end within ${1:-30} s"; return 1; }
    sleep 1.5   # what follows the insertion: History, the clipboard
}

# ------------------------------------------------------------------ History

# Prints "count<US>raw<US>refined" of the entries that are not in $1.
history_ids() { python3 -I -c 'import json,sys; print(" ".join(r["id"] for r in json.load(open(sys.argv[1]))))' "$DATA/history.json" 2>/dev/null; }
history_new() {
    python3 -I -c '
import json, sys
old = set(sys.argv[2].split())
new = [r for r in json.load(open(sys.argv[1])) if r["id"] not in old]
first = new[0] if new else {}
print("\x1f".join([str(len(new)), first.get("rawText", ""), first.get("refinedText", "")]))' "$DATA/history.json" "$1" 2>/dev/null \
        || printf '0\x1f\x1f\n'
}
# Sets NEW, RAW and REFINED from the entries added since a history_ids.
read_history() { IFS=$'\x1f' read -r NEW RAW REFINED < <(history_new "$1"); }
