#!/bin/bash
# Measures the local Parakeet models on fixed test sets and writes one
# results file per run, so a later model (a new FluidAudio release, or a
# Parakeet fine-tuned on your own voice) can be compared with the same numbers.
#
# Test sets:
#   librispeech  LibriSpeech test-clean, 2,620 read-speech clips, 5.4 hours.
#                The standard English benchmark: published numbers exist.
#   technical    10 developer-style sentences (technical-sentences.txt),
#                each spoken by 4 macOS voices with different English accents.
#                Synthetic speech: it shows vocabulary handling, not accuracy
#                on a real voice.
#   <folder>     Any folder of audio files with a refs.txt beside them,
#                "<file stem> <reference text>" per line. Use this for
#                recordings of your own voice.
#
# Usage: scripts/asr-eval/evaluate-parakeet.sh <work-dir> [v2|v3 ...] [--set librispeech|technical|<folder>]
#
# The work dir holds the downloaded models and test audio (about 2 GB). It is
# reused between runs, so only the first run downloads anything.

set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
EVAL="$ROOT/scripts/asr-eval"

[ $# -ge 1 ] || { sed -n 2,21p "$0"; exit 1; }
WORK="$(mkdir -p "$1" && cd "$1" && pwd)"; shift
MODELS=()
SETS=()
while [ $# -gt 0 ]; do
    case "$1" in
        v2|v3) MODELS+=("$1") ;;
        --set) SETS+=("$2"); shift ;;
        *) echo "unknown argument: $1"; exit 1 ;;
    esac
    shift
done
[ ${#MODELS[@]} -gt 0 ] || MODELS=(v2 v3)
[ ${#SETS[@]} -gt 0 ] || SETS=(librispeech technical)

echo "Building the probe"
(cd "$ROOT/Packages/LocalASR" && swift build -c release --product localasr-probe >/dev/null)
PROBE="$ROOT/Packages/LocalASR/.build/release/localasr-probe"

prepare_librispeech() {
    local dir="$WORK/librispeech"
    [ -f "$dir/refs.txt" ] && return
    mkdir -p "$dir"
    echo "Downloading LibriSpeech test-clean (346 MB)"
    curl -sSfL https://www.openslr.org/resources/12/test-clean.tar.gz | tar -xz -C "$dir"
    find "$dir/LibriSpeech/test-clean" -name "*.trans.txt" -exec cat {} + | sort > "$dir/refs.txt"
}

prepare_technical() {
    local dir="$WORK/technical"
    [ -f "$dir/refs.txt" ] && return
    mkdir -p "$dir"
    : > "$dir/refs.txt"
    # "Aman" is not used: two installed voices share that name, and `say`
    # wrote cut-off audio with it. Rishi is also Indian English.
    for voice in "Samantha" "Rishi" "Daniel" "Karen"; do
        local n=0
        while IFS= read -r line; do
            n=$((n + 1))
            local stem
            stem=$(printf "%s-%02d" "$voice" "$n")
            say -v "$voice" -o "$dir/$stem.wav" --data-format=LEI16@16000 "$line"
            echo "$stem $line" >> "$dir/refs.txt"
            # A clip that is too fast or too slow for its text is broken
            # audio, and it would be scored as model errors.
            local seconds words
            seconds=$(afinfo "$dir/$stem.wav" | awk '/estimated duration/ {print $3}')
            words=$(echo "$line" | wc -w)
            if ! awk -v w="$words" -v s="$seconds" 'BEGIN { r = w / s; exit !(r >= 1.2 && r <= 5) }'; then
                echo "Clip $stem has $words words in $seconds s: broken audio"
                rm -rf "$dir"
                exit 1
            fi
        done < "$EVAL/technical-sentences.txt"
    done
}

RESULTS="$WORK/results-$(date +%Y%m%d-%H%M%S).txt"
{
    echo "Parakeet evaluation, $(date)"
    echo "Mac: $(sysctl -n machdep.cpu.brand_string), $(( $(sysctl -n hw.memsize) / 1073741824 )) GB, macOS $(sw_vers -productVersion)"
    echo "Dictify commit: $(git -C "$ROOT" rev-parse --short HEAD)"
} > "$RESULTS"

for set in "${SETS[@]}"; do
    case "$set" in
        librispeech) prepare_librispeech; dir="$WORK/librispeech"; pattern="*.flac" ;;
        technical) prepare_technical; dir="$WORK/technical"; pattern="*.wav" ;;
        *) dir="$(cd "$set" && pwd)"; pattern="*.*" ;;
    esac
    files=()
    while IFS= read -r f; do files+=("$f"); done < <(find "$dir" -type f -name "$pattern" ! -name "*.txt" | sort)
    for model in "${MODELS[@]}"; do
        echo "Transcribing $set with $model (${#files[@]} files)"
        "$PROBE" "$WORK/models" "$model" download 2>/dev/null >/dev/null
        out="$WORK/$set-$model.jsonl"
        /usr/bin/time -l "$PROBE" "$WORK/models" "$model" transcribe "${files[@]}" > "$out" 2> "$out.time"
        {
            echo
            echo "== $set / $model"
            head -1 "$out"
            awk '/maximum resident set size/ {r = $1} /peak memory footprint/ {f = $1}
                 END {printf "peak memory: %.0f MB resident, %.0f MB footprint\n", r / 1048576, f / 1048576}' "$out.time"
            if [ "$set" = technical ]; then
                python3 -I "$EVAL/wer.py" "$dir/refs.txt" "$out" --show 5 --terms "$EVAL/technical-terms.txt"
            else
                python3 -I "$EVAL/wer.py" "$dir/refs.txt" "$out" --show 5
            fi
        } >> "$RESULTS"
    done
done

cat "$RESULTS"
echo
echo "Results: $RESULTS"
