#!/bin/bash
# Verifies end to end that AI refinement cleans up Parakeet dictations. Unlike
# Whisper, Parakeet keeps "um" and "uh", so a dictation that is not refined
# reaches the document with its fillers. The app is launched with Parakeet V2,
# each dictation is spoken with `say` into the microphone while a synthetic
# middle click holds the trigger, and the result is checked in TextEdit and in
# the training sample's refinement record.
#
#   A. a short phrase with a filler that carries a comma ("Okay, um, ...")
#        is refined, not skipped as a short utterance; no filler is inserted
#   B. a long dictation with fillers and a rhetorical question
#        the refinement is used, not rejected by the output guard; no filler
#        is inserted
#   C. a short clean phrase
#        still skips refinement, so short commands stay fast
#   D. (optional) your own recordings: set EXTRA_WAVS to a colon-separated
#        list of WAV files (training samples' audio.wav works); each is played into the microphone and must
#        reach the document without a filler
#
# Needs: the Debug build, Parakeet V2 downloaded in the Debug app (Speech
# Models page), an unlocked screen, a microphone and speakers, a Groq API key
# in the com.dictify.app.debug domain, and "Dictify Debug" allowed Microphone
# and Accessibility access.
#
# Usage: scripts/verify-parakeet-refinement.sh
# Leaves its evidence in $TMPDIR/dictify-parakeet-refinement (report.txt, the
# logs and a copy of every training sample it made).

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APP="build-debug/Build/Products/Debug/Dictify Debug.app"
DOMAIN="com.dictify.app.debug"
DATA="$HOME/Library/Application Support/Dictify-Debug"
SAMPLES="$DATA/TrainingData/samples"
FIXTURES="scripts/fixtures/clipboard-parking"
WORK="${TMPDIR:-/tmp}/dictify-parakeet-refinement"
FILLER_RE='\b(um+|uh+|uhm|erm)\b'

SHORT_FILLER="Okay, um, check it again"
LONG_QUESTION="So um I tried the new build this morning and uh the pairing screen still shows the old avatar. \
So what happens when I turn on the hotspot? It turns off the Wi-Fi, and uh the phone cannot reach the local page anymore. \
Um, maybe you can save the network name for now, so it connects later without me typing anything."
SHORT_CLEAN="Send me the report today."

pass=0 fail=0
check() { if [ "$2" = 1 ]; then printf '  PASS  %s\n' "$1"; pass=$((pass+1));
          else printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); fi; }
note()  { printf '        %s\n' "$1"; }
die()   { printf 'ABORT: %b\n' "$1" >&2; exit 2; }

# ---------------------------------------------------------------- preflight

[ -d "$APP" ] || die "no Debug build at $APP - run: xcodebuild -project Dictify.xcodeproj -scheme Dictify -configuration Debug -derivedDataPath build-debug ENABLE_DEBUG_DYLIB=NO build"
if ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | grep -q true; then
    die "the screen is locked - a dictation cannot be inserted into anything"
fi
[ "$(defaults read $DOMAIN dictify.hasAPIKey 2>/dev/null)" = "1" ] || die "no API key in the $DOMAIN domain"
[ "$(defaults read $DOMAIN middleMouseEnabled 2>/dev/null)" != "0" ] || die "middleMouseEnabled is off in the $DOMAIN domain"
[ -d "$DATA/SpeechModels/parakeet-tdt-0.6b-v2/Encoder.mlmodelc" ] \
    || die "Parakeet V2 is not downloaded - download it on the Debug app's Speech Models page first"
IFS=: read -r -a WAVS <<<"${EXTRA_WAVS:-}"
for wav in ${WAVS[@]+"${WAVS[@]}"}; do [ -f "$wav" ] || die "EXTRA_WAVS: no file at $wav"; done

rm -rf "$WORK"; mkdir -p "$WORK/samples" || die "cannot make $WORK"
xcrun swiftc -O "$FIXTURES/trigger.swift" -o "$WORK/trigger" 2>"$WORK/trigger.build" \
    || { cat "$WORK/trigger.build"; die "could not build trigger"; }

# The Debug domain is saved so the settings this run changes go back at the end.
defaults export $DOMAIN "$WORK/defaults-before.plist"

RELAUNCH=0
if pgrep -f "/Applications/Dictify.app/Contents/MacOS/Dictify" >/dev/null; then
    osascript -e 'tell application "Dictify" to quit' >/dev/null 2>&1
    sleep 2
    RELAUNCH=1
fi
pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1; sleep 1

VOLUME_WAS=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null)
osascript -e 'set volume output volume 55' >/dev/null 2>&1

cleanup() {
    [ -n "${APP_PID:-}" ] && kill "$APP_PID" >/dev/null 2>&1
    defaults import $DOMAIN "$WORK/defaults-before.plist"
    [ -n "$VOLUME_WAS" ] && osascript -e "set volume output volume $VOLUME_WAS" >/dev/null 2>&1
    osascript -e 'tell application "TextEdit" to close every document without saving' >/dev/null 2>&1
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1
    [ "$RELAUNCH" = 1 ] && open -a /Applications/Dictify.app >/dev/null 2>&1
}
trap cleanup EXIT

# ------------------------------------------------------------------ helpers

logs_since() {  # $1 = epoch seconds the window starts at
    /usr/bin/log show --last "$(( $(date +%s) - $1 + 2 ))s" \
        --predicate 'subsystem == "com.dictify.app"' --style compact 2>/dev/null \
        | grep "Dictify Debug"
}

frontmost() { osascript -e 'tell application "System Events" to get bundle identifier of first process whose frontmost is true' 2>/dev/null; }

# Settings are written while the app is not running: a `defaults write` from
# outside does not reliably reach a running app.
launch() {
    defaults write $DOMAIN transcriptionProvider -string parakeet-tdt-0.6b-v2
    defaults write $DOMAIN trainingDataCollectionEnabled -bool YES
    defaults write $DOMAIN refinementEnabled -bool YES
    "$PWD/$APP/Contents/MacOS/Dictify Debug" -stickEnabled NO -experimentalFeaturesEnabled '<true/>' >"$WORK/app.out" 2>&1 &
    APP_PID=$!; disown "$APP_PID"
    APP_STARTED_AT=$(date +%s)
    sleep 7
    kill -0 "$APP_PID" 2>/dev/null || { cat "$WORK/app.out"; die "the Debug app did not stay up"; }
    logs_since "$APP_STARTED_AT" | grep -q "Key monitors registered" \
        || die "the Debug build did not start its key monitors - give \"Dictify Debug\" Microphone and Accessibility access"
}

new_document() {
    osascript -e 'tell application "TextEdit" to close every document without saving' >/dev/null 2>&1
    osascript -e 'tell application "TextEdit" to make new document' >/dev/null 2>&1
    local tries=0
    while [ "$tries" -lt 10 ]; do
        osascript -e 'tell application "TextEdit" to activate' >/dev/null 2>&1
        sleep 0.8
        [ "$(frontmost)" = "com.apple.TextEdit" ] && { sleep 1; return 0; }
        tries=$((tries+1))
    done
    die "TextEdit would not come to the front"
}

document_text() { osascript -e 'tell application "TextEdit" to get text of front document' 2>/dev/null | tr -d '\n'; }

samples_list() { ls "$SAMPLES" 2>/dev/null | sort; }

# Holds the trigger while $1 (a command) plays into the microphone, for $2
# seconds, then waits for the pipeline to finish (insert, or error).
dictate() {
    [ "$(frontmost)" = "com.apple.TextEdit" ] || die "TextEdit is not in front - refusing to dictate"
    DICTATION_AT=$(date +%s)
    "$WORK/trigger" "$2" &
    local trigger_pid=$!
    sleep 0.9
    eval "$1"
    wait "$trigger_pid"
    local waited=0
    while [ "$waited" -lt 30 ]; do
        if logs_since "$DICTATION_AT" | grep -qE 'Accessibility insert landed|Clipboard paste (landed|unknown|missed)|Dictation parked|Pipeline error'; then
            sleep 2
            return 0
        fi
        sleep 1; waited=$((waited+1))
    done
    return 1
}

audio_seconds() {  # length of audio file $1, plus room to release the trigger
    afinfo "$1" 2>/dev/null | awk '/estimated duration/ { printf "%d\n", $3 + 2; found = 1 } END { if (!found) print 15 }'
}

spoken_seconds() {  # how long `say` takes for $1
    say -r 170 -o "$WORK/probe.aiff" "$1" 2>/dev/null
    audio_seconds "$WORK/probe.aiff"
}

# Prints "status, transcript, output" (unit-separated) from the newest training sample
# made since $1 (a samples_list snapshot), and copies the sample as $2.
refinement_of_new_sample() {
    local name s waited=0
    while [ "$waited" -lt 10 ]; do
        name=$(comm -13 <(echo "$1") <(samples_list) | head -1)
        s="$SAMPLES/$name"
        [ -n "$name" ] && [ -f "$s/refinement.json" ] && break
        sleep 1; waited=$((waited+1))
    done
    [ -n "$name" ] || { printf 'none\x1f\x1f\n'; return; }
    cp -R "$s" "$WORK/samples/$2" 2>/dev/null
    python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1]))
print("\x1f".join([r.get("status", ""), r.get("input") or "", r.get("output") or ""]).replace("\n", " "))' "$s/refinement.json"
}

has_filler() { echo "$1" | grep -qiE "$FILLER_RE"; }

# Runs one dictation and records what happened. $1 label, $2 play command,
# $3 hold seconds. Sets STATUS, RAW, OUTPUT, TYPED.
run() {
    local before
    before=$(samples_list)
    new_document
    dictate "$2" "$3" || note "the pipeline never reported an insertion"
    logs_since "$DICTATION_AT" >"$WORK/$1.log"
    TYPED=$(document_text)
    IFS=$'\x1f' read -r STATUS RAW OUTPUT < <(refinement_of_new_sample "$before" "$1")
    note "transcript: \"$RAW\""
    note "refinement: $STATUS"
    note "document:   \"$TYPED\""
}

echo "AI refinement with Parakeet V2, end to end"
echo
launch
logs_since "$APP_STARTED_AT" | grep -q "Speech model loaded: parakeet-tdt-0.6b-v2" && v=1 || v=0
check "Parakeet V2 is loaded at launch" "$v"
echo

# ------------------------------------------------------------------- A
echo "A. a short phrase with a filler that carries a comma"
run A "say -r 170 \"$SHORT_FILLER\"" "$(spoken_seconds "$SHORT_FILLER")"
has_filler "$RAW" && v=1 || v=0
check "Parakeet kept the filler in its transcript (the case under test)" "$v"
[ "$STATUS" = refined ] && v=1 || v=0
check "the phrase was refined, not skipped as a short utterance" "$v"
[ -n "$TYPED" ] && ! has_filler "$TYPED" && v=1 || v=0
check "no filler reached the document" "$v"
echo

# ------------------------------------------------------------------- B
echo "B. a long dictation with fillers and a rhetorical question"
run B "say -r 170 \"$LONG_QUESTION\"" "$(spoken_seconds "$LONG_QUESTION")"
has_filler "$RAW" && v=1 || v=0
check "Parakeet kept the fillers in its transcript (the case under test)" "$v"
[ "$STATUS" = refined ] && v=1 || v=0
check "the refinement was used, not rejected by the output guard" "$v"
grep -o 'GPT-OSS output rejected.*' "$WORK/B.log" | head -1 | while read -r line; do note "$line"; done
[ -n "$TYPED" ] && ! has_filler "$TYPED" && v=1 || v=0
check "no filler reached the document" "$v"
echo "$TYPED" | grep -qi "hotspot" && v=1 || v=0
check "the dictation's content reached the document" "$v"
echo

# ------------------------------------------------------------------- C
echo "C. a short clean phrase"
run C "say -r 170 \"$SHORT_CLEAN\"" "$(spoken_seconds "$SHORT_CLEAN")"
[ "$STATUS" = skippedShortUtterance ] && v=1 || v=0
check "refinement is still skipped for a short clean phrase" "$v"
echo "$TYPED" | grep -qi "report" && v=1 || v=0
check "the phrase reached the document" "$v"
echo

# ------------------------------------------------------------------- D
if [ -n "${EXTRA_WAVS:-}" ]; then
    echo "D. your own recordings"
    i=0
    for wav in ${WAVS[@]+"${WAVS[@]}"}; do
        i=$((i+1))
        echo "   D$i: $(basename "$(dirname "$wav")")/$(basename "$wav")"
        run "D$i" "afplay \"$wav\"" "$(audio_seconds "$wav")"
        case "$STATUS" in refined|skippedShortUtterance) v=1 ;; *) v=0 ;; esac
        check "D$i: refinement ran or the phrase was short and clean ($STATUS)" "$v"
        [ -n "$TYPED" ] && ! has_filler "$TYPED" && v=1 || v=0
        check "D$i: no filler reached the document" "$v"
    done
    echo
fi

{
    echo "verify-parakeet-refinement $(date)"
    echo "commit $(git rev-parse --short HEAD)$(git diff --quiet || echo ' (uncommitted changes)')"
    echo "passed $pass, failed $fail"
} >"$WORK/report.txt"
echo "Result: $pass passed, $fail failed. Evidence: $WORK"
[ "$fail" = 0 ]
