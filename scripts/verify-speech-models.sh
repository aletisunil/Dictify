#!/bin/bash
# Verifies end to end that local speech models and training mode work in a
# real dictation: the app is launched, a sentence is
# spoken with `say` into the microphone while a synthetic middle click holds
# the trigger, and the result is checked in TextEdit, History and the
# training data folder.
#
#   A. Parakeet V2 transcribes, training mode on
#        text lands; Whisper and Parakeet V3 also transcribe in the
#        background; the training sample has immutable audio, every
#        transcript with its time, the refinement inputs, output and time,
#        and the total time to insertion; refined text is not ground truth
#   B. Whisper transcribes, training mode off
#        text lands; no training data; no background transcriptions
#   C. the chosen local model (Parakeet V3) is missing, training mode on
#        the dictation fails with a clear message; nothing is inserted, so
#        the background Whisper text is never used as a fallback; the
#        failure and the audio are still recorded
#   D. a second dictation with Parakeet V2 after C
#        works again once the model is back
#
# Needs: the Debug build, both Parakeet models downloaded in the Debug app
# (Speech Models page), an unlocked screen, a microphone and speakers, a Groq
# API key in the com.dictify.app.debug domain, and "Dictify Debug" allowed
# Microphone and Accessibility access.
#
# Usage: scripts/verify-speech-models.sh
# Leaves its evidence in $TMPDIR/dictify-speech-models (report.txt plus a copy
# of every training sample it made).

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APP="build-debug/Build/Products/Debug/Dictify Debug.app"
DOMAIN="com.dictify.app.debug"
DATA="$HOME/Library/Application Support/Dictify-Debug"
MODELS="$DATA/SpeechModels"
SAMPLES="$DATA/TrainingData/samples"
FIXTURES="scripts/fixtures/clipboard-parking"
WORK="${TMPDIR:-/tmp}/dictify-speech-models"
SENTENCE="Please check the deployment logs before the release on Thursday afternoon"
KEYWORD="deployment"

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
for model in parakeet-tdt-0.6b-v2 parakeet-tdt-0.6b-v3; do
    [ -d "$MODELS/$model/Encoder.mlmodelc" ] || die "$model is not downloaded - download it on the Debug app's Speech Models page first"
done

rm -rf "$WORK"; mkdir -p "$WORK/samples" || die "cannot make $WORK"
for tool in trigger; do
    xcrun swiftc -O "$FIXTURES/$tool.swift" -o "$WORK/$tool" 2>"$WORK/$tool.build" \
        || { cat "$WORK/$tool.build"; die "could not build $tool"; }
done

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
    # Scenario C hides a model; it must come back whatever happened.
    [ -d "$WORK/hidden-v3" ] && [ ! -d "$MODELS/parakeet-tdt-0.6b-v3" ] && mv "$WORK/hidden-v3" "$MODELS/parakeet-tdt-0.6b-v3"
    # The whole Debug domain goes back as it was, which also undoes the
    # four keys this run writes.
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
launch() {  # $1 provider, $2 training mode on (1/0)
    [ -n "${APP_PID:-}" ] && { kill "$APP_PID" >/dev/null 2>&1; wait "$APP_PID" 2>/dev/null; }
    pkill -f "MacOS/Dictify Debug" >/dev/null 2>&1; sleep 1
    defaults write $DOMAIN transcriptionProvider -string "$1"
    defaults write $DOMAIN trainingDataCollectionEnabled -bool "$([ "$2" = 1 ] && echo YES || echo NO)"
    "$PWD/$APP/Contents/MacOS/Dictify Debug" -stickEnabled NO -experimentalFeaturesEnabled '<true/>' >"$WORK/app.out" 2>&1 &
    APP_PID=$!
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

# Speaks SENTENCE while the trigger holds the middle button, then waits for
# the pipeline to finish (insert, or error).
dictate() {
    [ "$(frontmost)" = "com.apple.TextEdit" ] || die "TextEdit is not in front - refusing to dictate"
    DICTATION_AT=$(date +%s)
    "$WORK/trigger" 6 &
    local trigger_pid=$!
    sleep 0.9
    say -r 180 "$SENTENCE"
    wait "$trigger_pid"
    local waited=0
    while [ "$waited" -lt 20 ]; do
        if logs_since "$DICTATION_AT" | grep -qE 'Accessibility insert landed|Clipboard paste (landed|unknown|missed)|Dictation parked|Pipeline error'; then
            sleep 1
            return 0
        fi
        sleep 1; waited=$((waited+1))
    done
    return 1
}

history_json() { python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))[0]; print(json.dumps(r))' "$DATA/history.json"; }
field() { python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); v=eval(sys.argv[2], {}, {"d": d}); print(v)' "$1" "$2"; }

# Waits until sample folder $1 holds $2 transcripts.
wait_transcripts() {
    local waited=0
    while [ "$waited" -lt 40 ]; do
        [ "$(ls "$1/transcripts" 2>/dev/null | grep -c json)" -ge "$2" ] && return 0
        sleep 1; waited=$((waited+1))
    done
    return 1
}

newest_sample() { comm -13 <(echo "$1") <(samples_list) | head -1; }

echo "Local speech models and training mode, end to end"
echo "  sentence: \"$SENTENCE\""
echo

# ------------------------------------------------------------------- A
echo "A. Parakeet V2 transcribes, training mode on"
launch parakeet-tdt-0.6b-v2 1
logs_since "$APP_STARTED_AT" | grep -q "Speech model loaded: parakeet-tdt-0.6b-v2" && v=1 || v=0
check "the main model is loaded at launch, before the first dictation" "$v"
logs_since "$APP_STARTED_AT" | grep -q "Speech model loaded: parakeet-tdt-0.6b-v3" && v=1 || v=0
check "training mode loads the other downloaded model too" "$v"
before=$(samples_list)
new_document
dictate || note "the pipeline never reported an insertion"
logs_since "$DICTATION_AT" >"$WORK/A.log"
typed=$(document_text); note "document: \"$typed\""
echo "$typed" | grep -qi "$KEYWORD" && v=1 || v=0
check "the dictation reached the document" "$v"
grep -q "Transcribed with parakeet-tdt-0.6b-v2" "$WORK/A.log" && v=1 || v=0
check "Parakeet V2 produced the inserted text" "$v"
note "$(grep -o 'Transcribed with.*' "$WORK/A.log" | head -1)"
# Only the refinement request may go to Groq before the text is inserted.
insert_line=$(grep -nE 'Accessibility insert landed|Clipboard paste' "$WORK/A.log" | head -1 | cut -d: -f1)
head -n "${insert_line:-0}" "$WORK/A.log" | grep -q "audio/transcriptions" && v=0 || v=1
check "no audio went to Groq before the text was inserted" "$v"

record=$(history_json)
[ "$(field "$record" 'd.get("provider")')" = "parakeet-tdt-0.6b-v2" ] && v=1 || v=0
check "the History record names Parakeet V2" "$v"

sleep 2
new=$(comm -13 <(echo "$before") <(samples_list))
count=$(echo "$new" | grep -c . )
[ "$count" = 1 ] && v=1 || v=0
check "exactly one training sample was made" "$v"
S="$SAMPLES/$(echo "$new" | head -1)"
wait_transcripts "$S" 3 && v=1 || v=0
check "Whisper and Parakeet V3 also transcribed it in the background" "$v"
cp -R "$S" "$WORK/samples/A" 2>/dev/null
python3 -I - "$S" "$typed" >"$WORK/A-sample.txt" 2>&1 <<'PY'
import hashlib, json, os, stat, sys
from pathlib import Path
s = Path(sys.argv[1]); typed = sys.argv[2].strip()
info = json.loads((s / "recording.json").read_text())
wav = (s / "audio.wav").read_bytes()
checks = {
    "audio hash matches recording.json": hashlib.sha256(wav).hexdigest() == info["audioSHA256"],
    "audio is 16 kHz mono 16-bit": info["sampleRate"] == 16000 and info["channelCount"] == 1 and info["bitsPerSample"] == 16
        and wav[22:24] == b"\x01\x00" and int.from_bytes(wav[24:28], "little") == 16000,
    "duration matches the samples": abs(info["durationSeconds"] - info["sampleCount"] / 16000) < 0.01 and info["durationSeconds"] > 3,
    "recorded from the microphone by Parakeet V2": info["inputSource"] == "microphone" and info["primaryProvider"] == "parakeet-tdt-0.6b-v2",
    "audio and metadata are read-only": all(not (os.stat(s / f).st_mode & (stat.S_IWUSR | stat.S_IWGRP | stat.S_IWOTH)) for f in ["audio.wav", "recording.json", "refinement.json"]),
}
t = {p.stem: json.loads(p.read_text()) for p in (s / "transcripts").glob("*.json")}
checks["three transcripts: V2 inserted, Whisper and V3 in the background"] = (
    sorted(t) == ["parakeet-tdt-0.6b-v2", "parakeet-tdt-0.6b-v3", "whisper-large-v3-turbo"]
    and t["parakeet-tdt-0.6b-v2"]["role"] == "primary"
    and t["whisper-large-v3-turbo"]["role"] == "background" and t["parakeet-tdt-0.6b-v3"]["role"] == "background")
checks["every transcript has text, model name, version and latency"] = all(
    x["text"] and x["modelName"] and x["modelVersion"] and x["latencyMs"] > 0 for x in t.values())
checks["only Whisper carries the dictionary prompt field"] = all(
    ("prompt" not in x or x["prompt"] is None) for k, x in t.items() if k.startswith("parakeet"))
r = json.loads((s / "refinement.json").read_text())
checks["refinement was recorded as refined, with model and timing"] = r["status"] in ("refined", "guardRejected") and r["modelName"] and r["latencyMs"]
checks["refinement instructions end with the transcript it refined"] = bool(r["instructions"]) and r["instructions"][-1] == {"role": "user", "content": r["input"]} and r["instructions"][0]["role"] == "system"
checks["refinement input is the main model's text"] = r["input"].lower().split()[:3] == t["parakeet-tdt-0.6b-v2"]["text"].lower().split()[:3]
checks["final text is what was inserted"] = (r["finalText"] or "").strip() == typed
checks["total time to insertion is recorded and covers transcription and refinement"] = (
    r.get("totalLatencyMs", 0) >= t["parakeet-tdt-0.6b-v2"]["latencyMs"] + r["latencyMs"])
checks["dictionary and snippets are snapshotted"] = isinstance(r["dictionary"], list) and isinstance(r["snippets"], list)
checks["no ground truth exists until the user verifies"] = not (s / "annotation.json").exists()
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
print("NOTE main: " + t["parakeet-tdt-0.6b-v2"]["text"])
print("NOTE whisper: " + (t["whisper-large-v3-turbo"]["text"] or ""))
print("NOTE v3: " + (t["parakeet-tdt-0.6b-v3"]["text"] or ""))
print("NOTE refined: " + (r["output"] or ""))
print("NOTE latency ms: " + ", ".join(f"{k} {x['latencyMs']}" for k, x in sorted(t.items())) + f", refinement {r['latencyMs']}, total {r.get('totalLatencyMs')}")
PY
while IFS= read -r line; do
    case "$line" in
        PASS*) check "${line#PASS }" 1 ;;
        FAIL*) check "${line#FAIL }" 0 ;;
        NOTE*) note "${line#NOTE }" ;;
        *) note "$line" ;;
    esac
done <"$WORK/A-sample.txt"
( : >"$S/audio.wav" ) 2>/dev/null && v=0 || v=1
check "the app's files cannot be overwritten in place (audio.wav refuses a write)" "$v"
echo

# ------------------------------------------------------------------- B
echo "B. Whisper transcribes, training mode off"
launch whisper-large-v3-turbo 0
before=$(samples_list)
new_document
dictate || note "the pipeline never reported an insertion"
logs_since "$DICTATION_AT" >"$WORK/B.log"
typed=$(document_text); note "document: \"$typed\""
echo "$typed" | grep -qi "$KEYWORD" && v=1 || v=0
check "the dictation reached the document" "$v"
grep -q "Transcribed with whisper-large-v3-turbo" "$WORK/B.log" && v=1 || v=0
check "Whisper produced the inserted text" "$v"
sleep 3
[ "$(samples_list)" = "$before" ] && v=1 || v=0
check "no training data was kept" "$v"
record=$(history_json)
[ "$(field "$record" 'd.get("provider")')" = "whisper-large-v3-turbo" ] && v=1 || v=0
check "History names Whisper" "$v"
grep -q "Training transcription " "$WORK/B.log" && v=0 || v=1
check "no background transcription ran" "$v"
echo

# ------------------------------------------------------------------- C
echo "C. the chosen local model (Parakeet V3) is missing, training mode on"
launch parakeet-tdt-0.6b-v3 1
mv "$MODELS/parakeet-tdt-0.6b-v3" "$WORK/hidden-v3" || die "could not hide the V3 model"
before=$(samples_list)
new_document
dictate || note "the pipeline never reported anything"
logs_since "$DICTATION_AT" >"$WORK/C.log"
grep -q "Pipeline error: .*not downloaded" "$WORK/C.log" && v=1 || v=0
check "the dictation fails with a 'not downloaded' message" "$v"
note "$(grep -o 'Pipeline error: .*' "$WORK/C.log" | head -1)"
sleep 2
S="$SAMPLES/$(newest_sample "$before")"
wait_transcripts "$S" 3 >/dev/null
[ -z "$(document_text)" ] && v=1 || v=0
check "nothing was inserted: the background Whisper text is not a fallback" "$v"
cp -R "$S" "$WORK/samples/C" 2>/dev/null
python3 -I -c '
import json, sys
from pathlib import Path
s = Path(sys.argv[1])
t = json.loads((s / "transcripts/parakeet-tdt-0.6b-v3.json").read_text())
r = json.loads((s / "refinement.json").read_text())
# A missing value is left out of the JSON, not written as null.
ok = (s / "audio.wav").exists() and t.get("text") is None and "not downloaded" in t.get("error", "") and r["status"] == "notReached"
print("1" if ok else "0")' "$S" 2>/dev/null | grep -q 1 && v=1 || v=0
check "the audio and the failure are still recorded" "$v"
mv "$WORK/hidden-v3" "$MODELS/parakeet-tdt-0.6b-v3"
echo

# ------------------------------------------------------------------- D
echo "D. Parakeet V2 again, after the failure"
launch parakeet-tdt-0.6b-v2 0
new_document
dictate || note "the pipeline never reported an insertion"
logs_since "$DICTATION_AT" >"$WORK/D.log"
typed=$(document_text); note "document: \"$typed\""
echo "$typed" | grep -qi "$KEYWORD" && v=1 || v=0
check "the dictation reached the document" "$v"
note "$(grep -o 'Transcribed with.*' "$WORK/D.log" | head -1)"
echo

{
    echo "verify-speech-models $(date)"
    echo "commit $(git rev-parse --short HEAD)$(git diff --quiet || echo ' (uncommitted changes)')"
    echo "passed $pass, failed $fail"
} >"$WORK/report.txt"
echo "Result: $pass passed, $fail failed. Evidence: $WORK"
[ "$fail" = 0 ]
