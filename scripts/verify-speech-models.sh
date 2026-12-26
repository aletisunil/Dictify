#!/bin/bash
# Verifies end to end that local speech models and training mode work in a
# real dictation: the app is launched, a sentence is spoken with `say` while a
# synthetic middle click holds the trigger, and the result is checked in a text
# window, History and the training data folder.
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
# Needs: the Debug build, Parakeet V2 downloaded in the Debug app (Speech
# Models page), an unlocked screen, a Groq API key in the Debug app, and
# "Dictify Debug" allowed Microphone and Accessibility access. A is skipped
# without Parakeet V3. The models are used as copies; yours stay in place.
#
# Usage: scripts/verify-speech-models.sh [A] [B] [C] [D]
# Output: $TMPDIR/dictify-speech-models/ - report.txt, the app's log and the
# training samples it made (data/TrainingData).

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

V2=parakeet-tdt-0.6b-v2 V3=parakeet-tdt-0.6b-v3 WHISPER=whisper-large-v3-turbo
SENTENCE="Please check the deployment logs before the release on Thursday afternoon"
KEYWORD="deployment"

choose_scenarios "A B C D" "$@"
need_api_key
begin speech-models
SAMPLES="$DATA/TrainingData/samples"
give_model $V2
take_over

start() {  # $1 = provider, $2 = training mode, true or false
    start_app -transcriptionProvider "$1" -trainingDataCollectionEnabled "<$2/>" \
        -refinementEnabled '<true/>' -experimentalFeaturesEnabled '<true/>'
}
samples()     { ls "$SAMPLES" 2>/dev/null; }
new_samples() { comm -13 <(echo "$1") <(samples); }
provider_in_history() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[0].get("provider"))' "$DATA/history.json" 2>/dev/null; }

# Waits until sample folder $1 holds $2 transcripts.
wait_transcripts() {
    for _ in $(seq 1 80); do
        [ "$(ls "$1/transcripts" 2>/dev/null | grep -c json)" -ge "$2" ] && return 0
        sleep 0.5
    done
    return 1
}

# One dictation into a new text window. Sets TYPED.
run() {
    open_field area
    dictate "$SENTENCE"
    wait_for_end
    TYPED=$(field_text)
    note "inserted: \"$TYPED\""
    logged "Transcribed with" && note "$(log_line "Transcribed with.*")"
}

for scenario in $SCENARIOS; do
case "$scenario" in
A)
    echo "A. Parakeet V2 transcribes, training mode on"
    if has_model $V3; then
        give_model $V3
        start $V2 true
        ok "the main model is loaded at launch, before the first dictation" wait_for_log "$APP_MARK" "Speech model loaded: $V2" 1
        ok "training mode loads the other downloaded model too" wait_for_log "$APP_MARK" "Speech model loaded: $V3" 60
        before=$(samples)
        run
        ok "the dictation was inserted" contains "$TYPED" "$KEYWORD"
        ok "Parakeet V2 produced the inserted text" logged "Transcribed with $V2"
        # Only the refinement request may go to Groq before the text is inserted.
        log_since "$MARK" | sed -E '/insert landed|Clipboard paste/q' >"$WORK/A-before-insert.log"
        ok "no audio went to Groq before the text was inserted" not grep -q "audio/transcriptions" "$WORK/A-before-insert.log"
        expect "the History record names Parakeet V2" $V2 "$(provider_in_history)"
        new=$(new_samples "$before")
        expect "exactly one training sample was made" 1 "$(echo "$new" | grep -c .)"
        S="$SAMPLES/$(echo "$new" | head -1)"
        ok "Whisper and Parakeet V3 also transcribed it in the background" wait_transcripts "$S" 3
        python3 -I - "$S" "$TYPED" >"$WORK/A-sample.txt" 2>&1 <<'PY'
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
                *Error*) check "the training sample can be read ($line)" 0 ;;
            esac
        done <"$WORK/A-sample.txt"
        ( : >"$S/audio.wav" ) 2>/dev/null && v=0 || v=1
        check "the app's files cannot be overwritten in place (audio.wav refuses a write)" "$v"
    else
        skipped "Parakeet V2 with training mode on" "$V3 is not downloaded"
    fi
    ;;
B)
    echo "B. Whisper transcribes, training mode off"
    start $WHISPER false
    before=$(samples)
    run
    ok "the dictation was inserted" contains "$TYPED" "$KEYWORD"
    ok "Whisper produced the inserted text" logged "Transcribed with $WHISPER"
    sleep 2
    ok "no training data was kept" [ "$(samples)" = "$before" ]
    expect "History names Whisper" $WHISPER "$(provider_in_history)"
    ok "no background transcription ran" not logged "Training transcription "
    ;;
C)
    echo "C. the chosen local model (Parakeet V3) is missing, training mode on"
    rm -rf "$DATA/SpeechModels/$V3"
    start $V3 true
    before=$(samples)
    run
    ok "the dictation fails with a 'not downloaded' message" logged "rror.*not downloaded"
    note "$(log_line "Pipeline error: .*")"
    S="$SAMPLES/$(new_samples "$before" | head -1)"
    wait_transcripts "$S" 3
    ok "nothing was inserted: the background Whisper text is not a fallback" [ -z "$(field_text)" ]
    ok "the audio and the failure are still recorded" python3 -I -c '
import json, sys
from pathlib import Path
s = Path(sys.argv[1])
t = json.loads((s / "transcripts/parakeet-tdt-0.6b-v3.json").read_text())
r = json.loads((s / "refinement.json").read_text())
# A missing value is left out of the JSON, not written as null.
assert (s / "audio.wav").exists() and t.get("text") is None and "not downloaded" in t.get("error", "") and r["status"] == "notReached"' "$S"
    ;;
D)
    echo "D. Parakeet V2 again, after a dictation that failed"
    start $V2 false
    run
    ok "the dictation was inserted" contains "$TYPED" "$KEYWORD"
    ;;
esac
echo
done
finish
