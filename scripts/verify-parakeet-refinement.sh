#!/bin/bash
# Verifies end to end that AI refinement cleans up Parakeet dictations. Unlike
# Whisper, Parakeet keeps "um" and "uh", so a dictation that is not refined
# reaches the document with its fillers. The app is launched with Parakeet V2,
# each dictation is spoken with `say` while a synthetic middle click holds the
# trigger, and the result is checked in a text window and in the training
# sample's refinement record.
#
#   A. a short phrase with a filler that carries a comma ("Okay, um, ...")
#        is refined, not skipped as a short utterance; no filler is inserted
#   B. a long dictation with fillers and a rhetorical question
#        the refinement is used, not rejected by the output guard; no filler
#        is inserted
#   C. a short clean phrase
#        still skips refinement, so short commands stay fast
#   D. (optional) your own recordings: set EXTRA_WAVS to a colon-separated
#        list of WAV files (training samples' audio.wav works); each is played
#        through the speakers into the microphone and must land without a filler
#
# Needs: the Debug build, Parakeet V2 downloaded in the Debug app (Speech
# Models page), an unlocked screen, a Groq API key in the Debug app, and
# "Dictify Debug" allowed Microphone and Accessibility access.
#
# Usage: scripts/verify-parakeet-refinement.sh [A] [B] [C] [D]
# Output: $TMPDIR/dictify-parakeet-refinement/ - report.txt, the app's log and
# the training samples it made (data/TrainingData).

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

FILLER_RE='\b(um+|uh+|uhm|erm)\b'
SHORT_FILLER="Okay, um, check it again"
LONG_QUESTION="So um I tried the new build this morning and uh the pairing screen still shows the old avatar. \
So what happens when I turn on the hotspot? It turns off the Wi-Fi, and uh the phone cannot reach the local page anymore. \
Um, maybe you can save the network name for now, so it connects later without me typing anything."
SHORT_CLEAN="Send me the report today."

choose_scenarios "A B C D" "$@"
IFS=: read -r -a WAVS <<<"${EXTRA_WAVS:-}"
for wav in ${WAVS[@]+"${WAVS[@]}"}; do [ -f "$wav" ] || die "EXTRA_WAVS: no file at $wav"; done
need_api_key
begin parakeet-refinement
SAMPLES="$DATA/TrainingData/samples"
give_model parakeet-tdt-0.6b-v2
take_over

start() { start_app -refinementEnabled '<true/>' -experimentalFeaturesEnabled '<true/>' -trainingDataCollectionEnabled '<true/>' "$@"; }

# Sets STATUS, RAW and OUTPUT from the training sample made since the
# snapshot $1 of the samples folder.
read_refinement() {
    local name=""
    for _ in $(seq 1 100); do
        name=$(comm -13 <(echo "$1") <(ls "$SAMPLES" 2>/dev/null) | head -1)
        [ -n "$name" ] && [ -f "$SAMPLES/$name/refinement.json" ] && break
        sleep 0.1
    done
    IFS=$'\x1f' read -r STATUS RAW OUTPUT < <(python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1]))
print("\x1f".join([r.get("status", ""), r.get("input") or "", r.get("output") or ""]).replace("\n", " "))' "$SAMPLES/$name/refinement.json" 2>/dev/null \
        || printf 'none\x1f\x1f\n')
}

has_filler() { echo "$1" | grep -qiE "$FILLER_RE"; }
clean()      { [ -n "$1" ] && ! has_filler "$1"; }

# run <command...>: one dictation, spoken by the command. Sets STATUS, RAW,
# OUTPUT and TYPED.
run() {
    local before; before=$(ls "$SAMPLES" 2>/dev/null)
    open_field area
    hold_while "$FIELD_POINT" "" "$@"
    wait_for_end
    TYPED=$(field_text)
    read_refinement "$before"
    note "transcript: \"$RAW\""
    note "refinement: $STATUS"
    note "inserted:   \"$TYPED\""
}

[ "$SCENARIOS" = D ] || start

for scenario in $SCENARIOS; do
case "$scenario" in
A)
    echo "A. a short phrase with a filler that carries a comma"
    run speak "$SHORT_FILLER"
    ok "Parakeet kept the filler in its transcript (the case under test)" has_filler "$RAW"
    ok "the phrase was refined, not skipped as a short utterance" [ "$STATUS" = refined ]
    ok "no filler was inserted" clean "$TYPED"
    ;;
B)
    echo "B. a long dictation with fillers and a rhetorical question"
    run speak "$LONG_QUESTION"
    ok "Parakeet kept the fillers in its transcript (the case under test)" has_filler "$RAW"
    ok "the refinement was used, not rejected by the output guard" [ "$STATUS" = refined ]
    logged "GPT-OSS output rejected" && note "$(log_line "GPT-OSS output rejected.*")"
    ok "no filler was inserted" clean "$TYPED"
    ok "the dictation's content was inserted" contains "$TYPED" hotspot
    ;;
C)
    echo "C. a short clean phrase"
    run speak "$SHORT_CLEAN"
    ok "refinement is still skipped for a short clean phrase" [ "$STATUS" = skippedShortUtterance ]
    ok "the phrase was inserted" contains "$TYPED" report
    ;;
D)
    echo "D. your own recordings"
    [ ${#WAVS[@]} -gt 0 ] || skipped "your own recordings" "EXTRA_WAVS is not set"
    if [ ${#WAVS[@]} -gt 0 ]; then
        # afplay cannot play into a chosen device, so these take the room's way.
        use_speakers
        start
        i=0
        for wav in "${WAVS[@]}"; do
            i=$((i+1))
            echo "   D$i: $(basename "$(dirname "$wav")")/$(basename "$wav")"
            run afplay "$wav"
            ok "D$i: refinement ran or the phrase was short and clean ($STATUS)" contains "refined skippedShortUtterance" "$STATUS"
            ok "D$i: no filler was inserted" clean "$TYPED"
        done
    fi
    ;;
esac
echo
done
finish
