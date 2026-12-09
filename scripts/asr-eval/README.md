# Local speech model evaluation

`evaluate-parakeet.sh` measures the local Parakeet models with fixed test sets.
Run it again after a FluidAudio upgrade or with a fine-tuned model, and compare
the new results file with the baseline below.

```bash
scripts/asr-eval/evaluate-parakeet.sh ~/dictify-asr-eval            # both models, both sets
scripts/asr-eval/evaluate-parakeet.sh ~/dictify-asr-eval v2 --set technical
scripts/asr-eval/evaluate-parakeet.sh ~/dictify-asr-eval v2 --set ~/my-recordings
```

The work folder keeps the models (about 950 MB) and LibriSpeech (about 1 GB),
so only the first run downloads them. The models are downloaded by
`Packages/LocalASR` through the same code the app uses.

## Test sets

| Set | What it is | What it tells you |
|---|---|---|
| `librispeech` | LibriSpeech test-clean: 2,620 read-speech clips, 5.4 hours | General English accuracy. Published numbers exist. |
| `technical` | `technical-sentences.txt`, 10 developer sentences, each spoken by 4 macOS voices (US, Indian, British, Australian English) | Whether technical terms come through. Synthetic speech, so it is not a measure of accuracy on a real voice. |
| a folder | Your audio files, with `refs.txt` (`<file stem> <text>` per line) | Accuracy on your voice. This is the set that matters for fine-tuning. |

## Measures

- **WER**: word error rate after normalization (lowercase, no punctuation,
  numbers spelled out). The normalizer in `wer.py` is simpler than NVIDIA's,
  so it reports a little more than the published numbers.
- **terms heard** (technical set only): a term counts when it is in the
  transcript, ignoring case and spaces. "Swift UI" counts as SwiftUI, because
  the dictionary and refinement fix spacing. "Grok" for Groq does not count.
- **rtfx**: seconds of audio per second of model time. Model loading and file
  decoding are not included.

## Baseline, 2026-12-08

Apple M4, 16 GB, macOS 27.0, FluidAudio 0.18.6, int8 encoder.

| | Parakeet TDT 0.6B V2 | Parakeet TDT 0.6B V3 |
|---|---|---|
| Download size on disk | 451 MB | 469 MB |
| Download and first compile | 40 s | 37 s |
| Load time (compiled) | 0.44 s | 0.32 s |
| Peak memory, resident / footprint | about 110 / 65 MB | about 130 / 65 MB |
| LibriSpeech test-clean WER | 2.02 % | 2.23 % |
| LibriSpeech speed | 138x real time | 133x real time |
| Model time per clip, median (clips median 5.8 s) | 49 ms | 47 ms |
| Model time per clip, 95th percentile | 84 ms | 117 ms |
| Model time, longest clip (35 s) | 156 ms | 271 ms |
| Technical set WER | 8.51 % | 11.5 to 11.6 % |
| Technical terms heard | 71 / 80 | 71 / 80 |

Most technical-set errors are spacing ("Swift UI", "test flight", "core ML").
The terms that are actually missed are names the models cannot know ("Grok"
for Groq, 4 of 4 times) and, on the Indian English voice, "Zcode" for Xcode and
"test flaw it" for TestFlight.

## Known traps

- The models give the same text for the same audio: two LibriSpeech runs
  matched word for word. `say` does not always give the same audio, so a fresh
  technical set can move by a few tenths of a point. The script keeps the
  clips in the work folder and reuses them, so compare runs on one folder.
- Resident memory counts the CoreML weights mapped from disk; the footprint
  (what Activity Monitor shows) does not. Neither includes Neural Engine
  memory. Measure in the app with both models loaded before relying on these.
- `say -v Aman` matches two installed voices and wrote cut-off audio (14 words
  in 1.7 s). The script uses Rishi instead, and stops when a clip's speaking
  rate is outside 1.2 to 5 words per second.
