#!/bin/bash
# Verifies end to end that a VoiceStick button press dictates through the
# stick's own microphone, not this Mac's.
#
# Hold the stick's front button, say a sentence, release. The script reads the
# unified log and checks the whole chain, including the negative case that
# matters most: that no local audio engine started while the stick was held.
#
# Usage: scripts/verify-stick-dictation.sh [window-seconds]   (default 120)

set -uo pipefail
WINDOW="${1:-120}"
LOG=$(/usr/bin/log show --last "${WINDOW}s" \
        --predicate 'subsystem == "com.dictify.app"' --style compact 2>/dev/null \
      | grep 'Dictify Debug')

pass=0 fail=0
check() { # description, regex
    if grep -qE "$2" <<<"$LOG"; then
        printf '  PASS  %s\n' "$1"; pass=$((pass + 1))
    else
        printf '  FAIL  %s\n' "$1"; fail=$((fail + 1))
    fi
}
refute() {
    if grep -qE "$2" <<<"$LOG"; then
        printf '  FAIL  %s\n' "$1"; fail=$((fail + 1))
    else
        printf '  PASS  %s\n' "$1"; pass=$((pass + 1))
    fi
}

echo "VoiceStick dictation, last ${WINDOW}s"
echo
check  "the link reached the device"              'stick\] found VS-'
check  "it bonded and read device info"           'stick\] device stick_s3'
check  "the audio stream opened at 16 kHz"        'stick\] audio stream [0-9]+ up at 16000 Hz'
check  "the button went down"                     'stick\] button primary down'
check  "the press started a recording"            'hotkey\] Trigger pressed'
check  "the button came back up"                  'stick\] button primary up'
check  "audio reached transcription"              'audio/transcriptions.*200'
check  "text was inserted"                        'watching [0-9]+ inserted word'
# The indicator's timer and the cap countdown follow the stick, not the
# Mac's idle microphone, which would hold them at 0.0s.
check  "the indicator timer followed the stick"   'from voicestick; the indicator showed [1-9][0-9]*\.[0-9]s'
refute "this Mac's microphone stayed shut"        'audio\] Engine started'
refute "no Opus decode errors"                    'stick\] opus decode failed'
refute "no dropped audio stream"                  'stick\] stream closed'

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS - $pass checks, stick microphone end to end"
else
    echo "FAIL - $fail of $((pass + fail)) checks failed"
fi
echo
echo "Held / released:"
grep -E 'stick\] button primary (down|up)' <<<"$LOG" | tail -6 | sed 's/^/  /'
echo "Words inserted:"
grep -oE 'watching [0-9]+ inserted word' <<<"$LOG" | tail -4 | sed 's/^/  /'
exit "$fail"
