#!/bin/bash
# Verifies that the VoiceStick link recovers from the four failures fixed in
# StickLink: a disconnect mid-hold, an "Off" that has to stay off, a dropped
# audio stream, and a bring-up that goes unanswered.
#
# Each scenario needs a physical action, so run one at a time:
#
#   1. disconnect   Hold the stick's button and keep holding it while you cut
#                   the stick's power (or walk out of range). The dictation
#                   must end on its own, and `fn` must work straight after.
#   2. off          With the stick connected, turn Experimental > VoiceStick
#                   off. The link must go quiet and stay quiet.
#   3. audio-drop   With the stick connected, make the device close the audio
#                   stream (unplug/replug its mic, or let the lease lapse).
#                   The link must reopen it without a reconnect.
#   4. bring-up     Power the stick on outside pairing mode, or power it off
#                   mid-connect, so a bring-up RPC goes unanswered.
#
# Usage: scripts/verify-stick-recovery.sh <scenario> [window-seconds]
#        scenario: disconnect | off | audio-drop | bring-up | all

set -uo pipefail

# --self-test checks these checks: it runs them over recorded logs of a
# recovered build and of each failure, and asserts they come out the right way
# round. Needs no device, so it also guards against the checks quietly
# rotting as log lines change.
if [ "${1:-}" = "--self-test" ]; then
    here="$(cd "$(dirname "$0")" && pwd)"
    fixtures="$here/fixtures/stick-recovery"
    selftest_fail=0
    expect() { # expected-exit, scenario, fixture, description
        local got
        STICK_LOG_FILE="$fixtures/$3" "$0" "$2" >/dev/null 2>&1
        got=$?
        if [ "$got" -eq "$1" ]; then
            printf '  PASS  %s\n' "$4"
        else
            printf '  FAIL  %s (expected exit %s, got %s)\n' "$4" "$1" "$got"
            selftest_fail=$((selftest_fail + 1))
        fi
    }
    echo "self test: the recovery checks over recorded logs"
    expect 0 all        recovered.log "a recovered build passes every scenario"
    expect 3 disconnect latched.log   "a latched trigger after a disconnect fails"
    expect 3 off        off-leak.log  "an Off that reconnects fails"
    expect 0 off        recovered.log "an Off followed by a deliberate On passes"
    echo
    [ "$selftest_fail" -eq 0 ] && echo "PASS - the checks discriminate" \
        || echo "FAIL - $selftest_fail self test checks failed"
    exit "$selftest_fail"
fi

SCENARIO="${1:-all}"
WINDOW="${2:-180}"

# STICK_LOG_FILE replaces the live log with a saved one. Used by the self
# test below, and handy for re-checking a log captured earlier.
if [ -n "${STICK_LOG_FILE:-}" ]; then
    LOG=$(cat "$STICK_LOG_FILE")
else
    LOG=$(/usr/bin/log show --last "${WINDOW}s" \
            --predicate 'subsystem == "com.dictify.app"' --style compact 2>/dev/null \
          | grep 'Dictify Debug')
fi

pass=0 fail=0 skip=0

check() { # description, regex
    if grep -qE "$2" <<<"$LOG"; then
        printf '  PASS  %s\n' "$1"; pass=$((pass + 1))
    else
        printf '  FAIL  %s\n' "$1"; fail=$((fail + 1))
    fi
}

refute() { # description, regex
    if grep -qE "$2" <<<"$LOG"; then
        printf '  FAIL  %s\n' "$1"; fail=$((fail + 1))
    else
        printf '  PASS  %s\n' "$1"; pass=$((pass + 1))
    fi
}

# The ordering checks are the point of this script: "it scanned" and "it
# scanned *after* being switched off" are different facts, and only the second
# one is the bug.
after() { # description, anchor-regex, regex-that-must-follow
    local tail
    tail=$(awk -v anchor="$2" 'matched { print } $0 ~ anchor { matched = 1 }' <<<"$LOG")
    if grep -qE "$3" <<<"$tail"; then
        printf '  PASS  %s\n' "$1"; pass=$((pass + 1))
    else
        printf '  FAIL  %s\n' "$1"; fail=$((fail + 1))
    fi
}

refute_after() { # description, anchor-regex, regex-that-must-not-follow
    local tail
    tail=$(awk -v anchor="$2" 'matched { print } $0 ~ anchor { matched = 1 }' <<<"$LOG")
    if grep -qE "$3" <<<"$tail"; then
        printf '  FAIL  %s\n' "$1"; fail=$((fail + 1))
    else
        printf '  PASS  %s\n' "$1"; pass=$((pass + 1))
    fi
}

refute_between() { # description, start-regex, end-regex, regex-that-must-not-appear
    local window
    window=$(awk -v a="$2" -v b="$3" '
        matched && $0 ~ b { matched = 0 }
        matched { print }
        $0 ~ a { matched = 1 }' <<<"$LOG")
    if grep -qE "$4" <<<"$window"; then
        printf '  FAIL  %s\n' "$1"; fail=$((fail + 1))
    else
        printf '  PASS  %s\n' "$1"; pass=$((pass + 1))
    fi
}

require() { # description, regex - skips the scenario when the setup never happened
    if grep -qE "$2" <<<"$LOG"; then
        return 0
    fi
    printf '  SKIP  %s (the scenario was not performed in the last %ss)\n' "$1" "$WINDOW"
    skip=$((skip + 1))
    return 1
}

scenario_disconnect() {
    echo "1. disconnect while the button is held"
    require "a disconnect" 'stick\] disconnected' || return
    check       "the hold was reported as released"   'stick\] releasing held button primary'
    after       "the release followed the disconnect" 'stick\] disconnected' \
                'stick\] releasing held button primary'
    # The latched-trigger bug ran the session to the 5-minute cap, so the
    # press-to-transcription gap is the signal. A recovered session reaches
    # transcription (or a short-tap cancel) right after the release.
    after       "the dictation closed after the release" 'stick\] releasing held button primary' \
                '(audio/transcriptions|Transcription cancelled|pipelineState)'
    echo "     check by hand: fn dictation works immediately after this"
}

scenario_off() {
    echo "2. Off stays off"
    require "the toggle being switched off" 'stick\] link disabled in Experimental settings' || return
    # Only the stretch between "off" and the next "on" counts: turning the
    # feature back on is allowed to scan, and that must not read as the bug.
    local off='stick\] link disabled in Experimental settings'
    local on='stick\] link enabled in Experimental settings'
    refute_between "it did not scan again while off"      "$off" "$on" \
                   'stick\] scanning for a VoiceStick'
    refute_between "it did not reconnect while off"       "$off" "$on" \
                   'stick\] (found VS-|reusing the already-connected)'
    refute_between "it did not re-open a stream while off" "$off" "$on" \
                   'stick\] (input|audio) stream [0-9]+ up'
}

scenario_audio_drop() {
    echo "3. a dropped audio stream reopens"
    require "an audio stream close" 'stick\] stream closed' || return
    after  "the audio stream came back up" 'stick\] stream closed' \
           'stick\] audio stream [0-9]+ up at'
    refute_after "it reopened without needing a reconnect" 'stick\] stream closed' \
                 'stick\] disconnected'
}

scenario_bring_up() {
    echo "4. a stalled bring-up retries"
    require "a stalled bring-up" 'stick\] bring-up stalled' || return
    after  "it scanned again after the stall" 'stick\] bring-up stalled' \
           'stick\] scanning for a VoiceStick'
    refute "it did not sit in Connecting" 'stick\] link state: connecting$'
}

echo "VoiceStick recovery, last ${WINDOW}s"
echo

case "$SCENARIO" in
    disconnect) scenario_disconnect ;;
    off)        scenario_off ;;
    audio-drop) scenario_audio_drop ;;
    bring-up)   scenario_bring_up ;;
    all)
        scenario_disconnect; echo
        scenario_off; echo
        scenario_audio_drop; echo
        scenario_bring_up
        ;;
    *)
        echo "unknown scenario: $SCENARIO" >&2
        echo "use one of: disconnect | off | audio-drop | bring-up | all" >&2
        exit 2
        ;;
esac

echo
if [ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]; then
    echo "PASS - $pass checks, $skip scenarios not performed"
elif [ "$fail" -eq 0 ]; then
    echo "NOTHING CHECKED - perform a scenario, then run this again"
    exit 1
else
    echo "FAIL - $fail of $((pass + fail)) checks failed, $skip scenarios not performed"
fi
exit "$fail"
