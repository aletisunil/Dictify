"""Word error rate for probe output.

usage: python3 -I wer.py <refs.tsv> <probe.jsonl> [--show N] [--terms FILE]

refs: "<id> <reference text>" per line. The id is the audio file's stem.
Normalisation: lowercase, digits spelled out for 0-99 and years, punctuation
removed, hyphens split. The same normalisation is applied to both sides.

--terms: one term per line. For each reference that contains a term, checks
whether the transcript has it, ignoring case and spaces: "Swift UI" counts
as SwiftUI, because a dictionary entry or refinement fixes the spacing, while
"Grok" for Groq does not. Reported as heard / expected.
"""
import json
import re
import sys
from pathlib import Path

ONES = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
TENS = "_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()


def two_digits(n):
    if n < 20:
        return ONES[n]
    t, o = divmod(n, 10)
    return TENS[t] + ("" if o == 0 else " " + ONES[o])


def spell(token):
    n = int(token)
    if n < 100:
        return two_digits(n)
    if 1100 <= n <= 1999 or 2010 <= n <= 2099:  # years: nineteen ninety
        hi, lo = divmod(n, 100)
        return two_digits(hi) + " " + ("hundred" if lo == 0 else ("o " + ONES[lo] if lo < 10 else two_digits(lo)))
    if n < 1000:
        h, rest = divmod(n, 100)
        return ONES[h] + " hundred" + ("" if rest == 0 else " " + two_digits(rest))
    return token


def normalise(text):
    text = text.lower().replace("’", "'")
    text = re.sub(r"(\d),(\d)", r"\1\2", text)
    text = re.sub(r"\d+", lambda m: " " + spell(m.group()) + " ", text)
    text = text.replace("-", " ")
    text = re.sub(r"[^a-z' ]", " ", text)
    text = re.sub(r"(^| )'|'( |$)", " ", text)
    return text.split()


def edit_distance(a, b):
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i]
        for j, y in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y)))
        prev = cur
    return prev[-1]


def main():
    refs = {}
    for line in Path(sys.argv[1]).read_text().splitlines():
        key, _, text = line.partition(" ")
        refs[key] = text
    show = int(sys.argv[sys.argv.index("--show") + 1]) if "--show" in sys.argv else 0
    terms = []
    if "--terms" in sys.argv:
        terms = [t for t in Path(sys.argv[sys.argv.index("--terms") + 1]).read_text().splitlines() if t.strip()]
    squash = lambda t: re.sub(r"[^a-z0-9]", "", t.lower())
    term_expected = term_heard = 0
    missed_terms = {}

    errors = words = clips = wrong_clips = 0
    audio = processing = 0.0
    worst = []
    for line in Path(sys.argv[2]).read_text().splitlines():
        row = json.loads(line)
        if "file" not in row:
            continue
        key = Path(row["file"]).stem
        if key not in refs:
            sys.exit(f"no reference for {key}")
        ref, hyp = normalise(refs[key]), normalise(row["text"])
        e = edit_distance(ref, hyp)
        errors += e
        words += len(ref)
        clips += 1
        wrong_clips += e > 0
        audio += row["audioSeconds"]
        processing += row["processingSeconds"]
        worst.append((e / max(len(ref), 1), key, refs[key], row["text"]))
        for term in terms:
            if squash(term) in squash(refs[key]):
                term_expected += 1
                if squash(term) in squash(row["text"]):
                    term_heard += 1
                else:
                    missed_terms[term] = missed_terms.get(term, 0) + 1

    missing = set(refs) - {Path(json.loads(l)["file"]).stem for l in Path(sys.argv[2]).read_text().splitlines() if "file" in l}
    if missing:
        sys.exit(f"{len(missing)} references have no transcript")
    summary = {
        "clips": clips,
        "words": words,
        "wer_percent": round(100 * errors / words, 2),
        "clips_with_errors": wrong_clips,
        "audio_seconds": round(audio, 1),
        "processing_seconds": round(processing, 2),
        "rtfx": round(audio / processing, 1),
    }
    if terms:
        summary["terms_heard"] = f"{term_heard}/{term_expected}"
        summary["terms_missed"] = dict(sorted(missed_terms.items(), key=lambda kv: -kv[1]))
    print(json.dumps(summary))
    for rate, key, ref, hyp in sorted(worst, reverse=True)[:show]:
        print(f"\n{key} ({rate:.0%})\n  ref: {ref}\n  hyp: {hyp}")


main()
