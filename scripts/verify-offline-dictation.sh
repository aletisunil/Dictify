#!/bin/bash
# Verifies end to end that a dictation made while the Mac is offline is not
# held up by the network.
#
# With a local speech model (Parakeet) the transcript is ready in under a
# second. Refinement needs Groq; offline it must fail at once, so that the raw
# transcript goes in. Before the fix the request waited for a connection for
# the whole resource timeout, three times: about nine minutes.
#
#   1. an online dictation is refined and inserted   (the setup works)
#   2. an offline dictation is inserted fast         (within OFFLINE_LIMIT seconds)
#   3. refinement was tried offline and fell back    (not skipped as too short)
#
# THIS TURNS WI-FI OFF for up to about a minute, then back on, also when the
# run fails or is stopped. It refuses to run when the Mac is online through
# anything but Wi-Fi, since turning Wi-Fi off would then not take it offline.
#
# Needs: the Debug build, an unlocked screen, Parakeet V2 downloaded and a Groq
# API key in the Debug app, and "Dictify Debug" allowed Microphone and
# Accessibility access.
#
# Usage: scripts/verify-offline-dictation.sh
# Output: $TMPDIR/dictify-offline-dictation/ - report.txt and the app's log.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/e2e.sh

OFFLINE_LIMIT=10     # seconds from release to insertion that count as a pass
OFFLINE_WAIT=45      # how long to wait for it before giving up
# Both long enough, and the first with a filler, so refinement is not skipped
# as a short clean utterance.
ONLINE_SENTENCE="So um this is the warm up dictation for the test"
OFFLINE_SENTENCE="Please insert this dictation while the Mac has no internet"

online() { curl -s -o /dev/null --max-time 4 https://api.groq.com/openai/v1/models; }
wifi_on() {
    [ "$(networksetup -getairportpower "$WIFI" | awk '{print $NF}')" = On ] && return
    networksetup -setairportpower "$WIFI" on >/dev/null 2>&1
    for _ in $(seq 1 30); do online && return; sleep 2; done
}

[ $# = 0 ] || die "this check is one story and takes no scenarios"
need_api_key
WIFI=$(networksetup -listallhardwareports | awk '/Hardware Port: Wi-Fi/{getline; print $2}')
[ -n "$WIFI" ] || die "this Mac has no Wi-Fi port"
[ "$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')" = "$WIFI" ] \
    || die "the Mac is not online through Wi-Fi ($WIFI) - turning Wi-Fi off would not take it offline"
online || die "the Mac cannot reach api.groq.com to begin with"
begin offline-dictation
give_model parakeet-tdt-0.6b-v2
take_over

# Seconds from letting go of the key until text is in the field, or nothing.
seconds_until_inserted() {  # $1 = seconds to wait
    python3 -I -c '
import subprocess, sys, time
start = time.time()
while time.time() - start < float(sys.argv[1]):
    if subprocess.run([sys.argv[2]], capture_output=True, text=True).stdout.partition(" text=")[2].strip():
        print(f"{time.time() - start:.1f}"); break
    time.sleep(0.1)' "$1" "$TOOLS/axfield"
}

start_app -refinementEnabled '<true/>'
open_field area
dictate "$ONLINE_SENTENCE"
took=$(seconds_until_inserted 40)
refined=0; wait_for_log "$MARK" "chat/completions → 200" 2 && refined=1
note "inserted after: ${took:-never}s   refined: $([ "$refined" = 1 ] && echo yes || echo no)   text: \"$(field_text)\""
[ -n "$took" ] && [ "$refined" = 1 ] && v=1 || v=0
check "1. an online dictation was refined and inserted" "$v"
[ "$v" = 1 ] || die "the online dictation did not work, so the offline one would prove nothing"

open_field area
at_end wifi_on
networksetup -setairportpower "$WIFI" off || die "could not turn Wi-Fi off"
for _ in $(seq 1 10); do online || break; sleep 1; done
online && die "still online with Wi-Fi off"
note "Wi-Fi off"
dictate "$OFFLINE_SENTENCE"
took=$(seconds_until_inserted $OFFLINE_WAIT)
text=$(field_text)
wifi_on
note "Wi-Fi on again"
note "inserted after: ${took:-more than $OFFLINE_WAIT}s   text: \"$text\""
[ -n "$took" ] && [ "${took%.*}" -lt $OFFLINE_LIMIT ] && v=1 || v=0
check "2. an offline dictation was inserted within ${OFFLINE_LIMIT}s" "$v"
ok "3. refinement was tried offline and fell back to the transcript" logged "Refinement failed"
trace "Recorded|Transcribed|chat/completions|offline:|network error|Refinement failed"
echo
finish
