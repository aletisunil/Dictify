#!/bin/bash
# Verifies the first-run setup end to end, in the real app and the real window.
#
# The ways it could fail, written down before the code:
#
#   new-user    the setup counts as finished because a model or a key is there;
#               it starts over after a quit; a stopped or cancelled download
#               leaves files or a dead end; a wrong Groq key is accepted;
#               macOS asks for a permission before the page that explains it;
#               the Accessibility page names a page macOS does not have, or
#               leaves Dictify out of the list there
#   looks       a page ignores the light or dark appearance, or a change of it
#               while the window is open; an idle page keeps the Mac busy
#   dictation   the line moves in silence, or not for a voice; trying the key
#               records something; a quick tap says nothing; the first real
#               dictation does not land; the window that opens afterwards asks
#               for an API key nobody needs; closing the setup leaves the
#               microphone on; closing a replay leaves the hotkey dead
#   leaving     closed on the try page, Dictify looks ready but its key is dead;
#               leaving that page with the key held keeps recording; closed
#               while Groq checks a key, the microphone comes on; a middle click
#               that was only tried out stays on; a microphone that is gone
#               for a moment is forgotten
#   failing     a model that does not load looks ready or makes the page loop;
#               the setup deletes a download from the settings
#
# new-user runs a renamed copy of the Debug build with its own bundle
# identifier, settings, data folder and Keychain item. The others run
# "Dictify Debug" itself, which has the permissions, with a data folder of
# their own; its settings are put back at the end.
#
# dictation plays its voice straight into a virtual audio device that Dictify
# listens to, so the room does not matter: the one Microsoft Teams installs, or
# BlackHole. Without one it uses the speakers and the microphone, and needs a
# quiet room.
#
# Needs: the Debug build, an unlocked screen, Accessibility and Screen Recording
# access for the terminal, python3 with Pillow. dictation, leaving
# and failing also need "Dictify Debug" allowed Microphone and Accessibility, and
# a downloaded Parakeet V2, taken from the Debug app or from DICTIFY_MODELS.
# Leave the Mac alone while it runs, about a minute for each part. `looks`
# switches macOS between light and dark once and back.
#
# Usage: scripts/verify-onboarding.sh [new-user] [looks] [dictation] [leaving] [failing]
# new-user and looks can run at the same time, as two calls. dictation,
# leaving and failing need the Debug build and the keyboard focus for themselves.
# The report and a screenshot of every page are in $TMPDIR/dictify-onboarding/,
# or dictify-onboarding-<parts>/ when parts are named.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APP="${DICTIFY_APP:-$PWD/build-debug/Build/Products/Debug/Dictify Debug.app}"
MODELS="${DICTIFY_MODELS:-$HOME/Library/Application Support/Dictify-Debug/SpeechModels}"
WORK="${TMPDIR:-/tmp}/dictify-onboarding"
[ $# -gt 0 ] && WORK="$WORK-$(echo "$*" | tr ' ' '-')"
DEBUG_DOMAIN="com.dictify.app.debug"
COPY_DOMAIN="com.dictify.app.freshuser"
KEYCHAIN="com.dictify.setupcheck"
PARTS="${*:-new-user looks dictation leaving failing}"
SENTENCE="Um, let's meet at four, no, five tomorrow. And uh, bring the notes."

pass=0 fail=0
check() { if [ "$2" = "$3" ]; then printf '  PASS  %s\n' "$1"; pass=$((pass+1));
          else printf '  FAIL  %s (expected "%s", got "%s")\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }
note()  { printf '        %s\n' "$1"; }
die()   { printf 'ABORT: %b\n' "$1" >&2; exit 2; }

[ -d "$APP" ] || die "no Debug build at $APP - run: xcodebuild -project Dictify.xcodeproj -scheme Dictify -configuration Debug -derivedDataPath build-debug ENABLE_DEBUG_DYLIB=NO build"
ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | grep -q true && die "the screen is locked"

mkdir -p "$WORK" && rm -rf "${WORK:?}"/{*.png,*.txt,*.log,data,copy,readonly} || die "cannot use $WORK"
exec > >(tee "$WORK/report.txt") 2>&1
for tool in dock-visibility/axui onboarding/micuse onboarding/settingspage onboarding/tempmic clipboard-parking/trigger; do
    xcrun swiftc -O "scripts/fixtures/$tool.swift" -o "$WORK/$(basename "$tool")" 2>"$WORK/$(basename "$tool")-build.txt" &
done
wait
for tool in axui micuse settingspage tempmic trigger; do [ -x "$WORK/$tool" ] || { cat "$WORK/$tool-build.txt"; die "could not build $tool"; }; done

# ------------------------------------------------------------------ helpers

NAME=""        # executable name of the app under test
DARK_WAS=$(defaults read -g AppleInterfaceStyle 2>/dev/null)
SAVED=0 RELAUNCH=0 VOLUME_WAS="" TEMPMIC=""
OFFLINE=0      # 1 starts the app without a network

ax()     { "$WORK/axui" "$@" 2>/dev/null; }
press()  { ax button "$NAME" "$1" || { note "no button \"$1\""; return 1; }; }
has()    { ax texts "$NAME" | grep -qF "$1" && echo yes || echo no; }
# Waits up to $2 seconds (default 8) for a text to show.
await()  { local n=$(( ${2:-8} * 5 )); while [ "$n" -gt 0 ]; do [ "$(has "$1")" = yes ] && { echo yes; return; }; sleep 0.2; n=$((n-1)); done; echo no; }
shot()   { screencapture -x -o -l "$(ax windowid "$NAME")" "$WORK/$1.png"; }
look()   { python3 -I scripts/fixtures/onboarding/shot.py "$1" "$WORK/$2.png"; }
swing()  { shot "$1"; look swing "$1"; }
set_dark() { osascript -e "tell application \"System Events\" to tell appearance preferences to set dark mode to $1" >/dev/null; }

stop_app() {
    [ -n "$NAME" ] && pkill -x "$NAME" 2>/dev/null
    for _ in $(seq 1 30); do pgrep -x "$NAME" >/dev/null || break; sleep 0.1; done
}
cleanup() {
    stop_app
    [ "$(defaults read -g AppleInterfaceStyle 2>/dev/null)" = "$DARK_WAS" ] || set_dark "$([ -n "$DARK_WAS" ] && echo true || echo false)"
    [ -n "$VOLUME_WAS" ] && osascript -e "set volume output volume $VOLUME_WAS" >/dev/null 2>&1
    if [ "$SAVED" = 1 ]; then
        defaults delete "$DEBUG_DOMAIN" >/dev/null 2>&1
        defaults import "$DEBUG_DOMAIN" "$WORK/debug-settings.plist"
    fi
    defaults delete "$COPY_DOMAIN" >/dev/null 2>&1
    tccutil reset All "$COPY_DOMAIN" >/dev/null 2>&1
    security delete-generic-password -s "$KEYCHAIN" >/dev/null 2>&1
    [ -d "$WORK/readonly" ] && chmod u+w "$WORK/readonly"
    [ -n "$TEMPMIC" ] && kill "$TEMPMIC" 2>/dev/null
    rm -rf "$WORK/data" "$WORK/copy" "$WORK/readonly"
    [ "$RELAUNCH" = 1 ] && open -a /Applications/Dictify.app
}
trap cleanup EXIT

# The Debug build itself, with its settings emptied and a data folder of our own.
use_debug_build() {
    NAME="Dictify Debug"; DOMAIN="$DEBUG_DOMAIN"
    [ "$SAVED" = 1 ] && return
    if pgrep -f /Applications/Dictify.app/Contents/MacOS >/dev/null; then
        osascript -e 'tell application "Dictify" to quit' >/dev/null 2>&1; RELAUNCH=1
    fi
    stop_app
    defaults export "$DEBUG_DOMAIN" "$WORK/debug-settings.plist" || die "could not save the Debug build's settings"
    SAVED=1
}
# launch <key> <type> <value> ...: a user with exactly these settings.
launch_fresh() {
    stop_app
    defaults delete "$DOMAIN" >/dev/null 2>&1
    defaults write "$DOMAIN" SUEnableAutomaticChecks -bool NO
    defaults write "$DOMAIN" debugDataDirectory -string "$WORK/data"
    defaults write "$DOMAIN" debugKeychainService -string "$KEYCHAIN"
    while [ $# -gt 0 ]; do defaults write "$DOMAIN" "$1" "$2" "$3"; shift 3; done
    launch
}
launch() {
    if [ "$OFFLINE" = 1 ]; then
        sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip))' \
            "$APP/Contents/MacOS/Dictify Debug" >"$WORK/app-output.txt" 2>&1 & disown
    elif [ "$NAME" = "Dictify Debug" ]; then
        "$APP/Contents/MacOS/Dictify Debug" >"$WORK/app-output.txt" 2>&1 & disown
    else
        open -F "$WORK/copy/$NAME.app"
    fi
    for _ in $(seq 1 50); do ax windowid "$NAME" >/dev/null && return; sleep 0.2; done
    die "$NAME opened no window"
}
give_models() {
    [ -d "$MODELS/parakeet-tdt-0.6b-v2" ] || die "no Parakeet V2 in $MODELS"
    mkdir -p "$WORK/data/SpeechModels"
    cp -Rc "$MODELS/parakeet-tdt-0.6b-v2" "$WORK/data/SpeechModels/" || die "could not clone the model"
}
model_kb() { du -sk "$WORK/data/SpeechModels" 2>/dev/null | cut -f1; }

# -------------------------------------------------------------------- parts

new_user() {
    echo "A new user"
    NAME="DictifyFreshUser"; DOMAIN="$COPY_DOMAIN"
    mkdir -p "$WORK/copy"; cp -Rc "$APP" "$WORK/copy/$NAME.app"
    mv "$WORK/copy/$NAME.app/Contents/MacOS/Dictify Debug" "$WORK/copy/$NAME.app/Contents/MacOS/$NAME"
    for key in CFBundleExecutable CFBundleName CFBundleDisplayName; do
        plutil -replace "$key" -string "$NAME" "$WORK/copy/$NAME.app/Contents/Info.plist"
    done
    plutil -replace CFBundleIdentifier -string "$DOMAIN" "$WORK/copy/$NAME.app/Contents/Info.plist"
    # A Debug build also looks for its libraries in the build folder. If that is
    # in Documents, macOS would ask whether the copy may read Documents.
    install_name_tool -delete_rpath "$(dirname "$APP")/PackageFrameworks" "$WORK/copy/$NAME.app/Contents/MacOS/$NAME" 2>/dev/null
    codesign --force --sign - "$WORK/copy/$NAME.app" 2>/dev/null || die "could not sign the copy"
    tccutil reset All "$DOMAIN" >/dev/null 2>&1

    local since; since=$(date '+%Y-%m-%d %H:%M:%S')
    launch_fresh
    check "the setup opens on its first page" yes "$(await "Hold a key, say what you mean, and it lands wherever your cursor is.")"
    press "Set up Dictify"
    check "On this Mac is suggested" yes "$(await "stays" >/dev/null; ax selected "$NAME" | grep -q '^On this Mac' && echo yes || echo no)"
    press "Download and continue"
    check "the download runs while the setup goes on" yes "$(await "Downloading your speech model")"
    check "  the Groq key is optional" yes "$(ax enabled "$NAME" "Not now")"
    check "  nothing to save yet" no "$(ax enabled "$NAME" "Save key")"

    ax fill "$NAME" "sk-this-is-not-a-groq-key"; sleep 0.3; press "Save key"
    check "something that is not a Groq key is refused" yes "$(await "Groq keys start with gsk_. Copy the whole key and paste it again.")"
    ax fill "$NAME" "gsk_thisIsNotARealKeyThisIsNotAReal"; sleep 0.3; press "Save key"
    check "a key Groq does not know is refused" yes "$(await "Groq did not accept this key. Copy it again, or create a new one.")"

    press Back; sleep 0.8; press "In the cloud"; sleep 0.3; press Continue
    check "changed to the cloud: the page asks for the key" yes "$(await "One free key covers both jobs: turning speech into text, and tidying it up afterwards.")"
    local kb=""; for _ in $(seq 1 25); do kb=$(model_kb); [ "${kb:-0}" -lt 100 ] && break; sleep 0.2; done
    check "  the download stopped and left nothing behind" yes "$([ "${kb:-0}" -lt 100 ] && echo yes || echo "$kb KB")"
    press Back; sleep 0.8; press "On this Mac"; sleep 0.3; press "Download and continue"
    check "changed back: it downloads again" yes "$(await "Downloading your speech model")"
    press "Not now"
    check "next is the microphone" yes "$(await "It listens only while you hold your key. The moment you let go, the microphone is off.")"

    check "  and macOS has asked for nothing so far" 0 "$(asked "$since")"

    stop_app; launch
    check "quit and opened again: still on the microphone page" yes "$(await "It listens only while you hold your key. The moment you let go, the microphone is off.")"
    check "  the download goes on" yes "$(await "Downloading your speech model")"

    stop_app; since=$(date '+%Y-%m-%d %H:%M:%S')
    launch_fresh transcriptionProvider -string parakeet-tdt-0.6b-v2 onboardingStep -int 4
    check "the Accessibility page opens" yes "$(await "Privacy & Security")"
    check "  and macOS did not ask for the microphone at launch" 0 "$(asked "$since")"
    press "Open System Settings"; sleep 3
    check "  it names the page that macOS opens" yes "$(has "$("$WORK/settingspage" title)")"
    check "  and Dictify can be chosen there" yes "$("$WORK/settingspage" offers "$NAME")"
    shot accessibility-ask

    # A model that is there is not proof of a finished setup.
    stop_app; rm -rf "$WORK/data"
    if [ -d "$MODELS/parakeet-tdt-0.6b-v2" ]; then
        give_models; launch
        check "quit with the model downloaded: the setup is still not finished" yes "$(await "Privacy & Security")"
        stop_app
    fi

    mkdir -p "$WORK/readonly"; chmod u-w "$WORK/readonly"
    launch_fresh debugDataDirectory -string "$WORK/readonly/data" onboardingStep -int 1
    await stays >/dev/null; press "Download and continue"
    check "a download that fails says so" yes "$(await "The speech model is not ready.")"
    shot download-failed
    chmod u+w "$WORK/readonly"; press "Try again"
    check "  Try again starts it" yes "$(await "Downloading your speech model")"
    stop_app
}

# How often macOS asked the person something about the app since then.
asked() { /usr/bin/log show --start "$1" --style compact --predicate "process == \"tccd\" AND eventMessage BEGINSWITH \"AUTHREQ_PROMPTING\" AND eventMessage CONTAINS \"$DOMAIN\"" 2>/dev/null | grep -c "AUTHREQ_PROMPTING"; }

PAGES="welcome engine refinement microphone accessibility key try done"

looks() {
    echo "Light and dark"
    use_debug_build; rm -rf "$WORK/data"; give_models
    set_dark true; sleep 1
    # With a saved page: a model without one is taken for a finished setup.
    launch_fresh transcriptionProvider -string parakeet-tdt-0.6b-v2 onboardingStep -int 0
    sleep 4.2
    local page first=1
    for page in $PAGES; do
        if [ "$first" = 0 ]; then
            case "$prev" in welcome) press "Set up Dictify" ;; refinement) press "Not now" ;; *) press Continue ;; esac
            sleep 1.7
        fi
        shot "dark-$page"; first=0; prev=$page
        check "dark: $page" "dark $([ "$page" = welcome ] && echo paper || echo blue)" "$(look paper "dark-$page") $(look stage "dark-$page")"
    done
    # The window stays open while macOS changes.
    set_dark false; sleep 1.5
    for page in done try key accessibility microphone refinement engine welcome; do
        [ "$page" = done ] || { press Back; sleep 1.7; }
        shot "light-$page"
        check "light: $page" "light $([ "$page" = welcome ] && echo paper || echo blue)" "$(look paper "light-$page") $(look stage "light-$page")"
    done
    press "Set up Dictify"; sleep 3
    check "an idle page costs nothing" yes "$(top -l 3 -s 1 -pid "$(pgrep -x "$NAME")" -stats cpu | tail -1 | awk '{print ($1 < 3) ? "yes" : $1 "% CPU"}')"
    stop_app
    set_dark "$([ -n "$DARK_WAS" ] && echo true || echo false)"
}

# Where the test voice goes in, as "name" and "uid", or empty for the speakers.
VOICE_DEVICE="" VOICE_UID=""
find_voice_device() {
    local known; known=$(say -a '?')
    if grep -q "Microsoft Teams Audio" <<<"$known"; then VOICE_DEVICE="Microsoft Teams Audio" VOICE_UID="MSLoopbackDriverDevice_UID"
    elif grep -q "BlackHole 2ch" <<<"$known"; then VOICE_DEVICE="BlackHole 2ch" VOICE_UID="BlackHole2ch_UID"
    else
        note "no virtual audio device: using the speakers and the microphone"
        VOLUME_WAS=$(osascript -e 'output volume of (get volume settings)'); osascript -e 'set volume output volume 55'
    fi
}
speak() { say -r 180 ${VOICE_DEVICE:+-a "$VOICE_DEVICE"} "$1"; }

# hold <seconds> [say]: holds the middle button on the window, speaking if asked.
hold() {
    # shellcheck disable=SC2086
    "$WORK/trigger" "$1" $POINT & local pid=$!
    [ -n "${2:-}" ] && { sleep 0.8; speak "$2"; }
    wait "$pid"
}
# Holds the key over the window: "yes" when Dictify records meanwhile.
key_records() {
    # shellcheck disable=SC2086
    "$WORK/trigger" 1.6 $POINT & local pid=$!
    sleep 1.1; "$WORK/micuse" "$NAME"; wait "$pid"; sleep 1
}
# By process number: macOS names a process in the log after the first program it
# saw with the same build, which may be the copy from new-user.
logged() { /usr/bin/log show --start "$1" --style compact --predicate "subsystem == \"com.dictify.app\" AND processID == $(pgrep -x "$NAME")" 2>/dev/null | grep -cE "$2"; }

dictation() {
    echo "The first dictation"
    use_debug_build; rm -rf "$WORK/data"; give_models
    find_voice_device
    launch_fresh transcriptionProvider -string parakeet-tdt-0.6b-v2 onboardingStep -int 3 selectedInputDeviceUID -string "$VOICE_UID"
    read -r X Y _ _ <<<"$(ax frame "$NAME")"; POINT="$((X + 695)) $((Y + 400))"

    check "microphone page: listening" yes "$(await "If it stays flat while you talk, choose another microphone." >/dev/null; sleep 1.5; "$WORK/micuse" "$NAME")"
    local quiet loud=0 now
    sleep 1; quiet=$(swing line-quiet)
    check "  silence: the line is flat" yes "$([ "$quiet" -le 12 ] && echo yes || echo "$quiet points high")"
    speak "This is a voice, and the line should follow it for a while." & local speaker=$!
    for i in 1 2 3 4 5 6; do sleep 0.3; now=$(swing "line-voice-$i"); [ "$now" -gt "$loud" ] && loud=$now; done; wait "$speaker"
    check "  a voice: the line moves" yes "$([ "$loud" -ge 40 ] && echo yes || echo "$loud points high")"
    note "line height: $quiet in silence, $loud with a voice"

    press Continue; sleep 1
    check "next page: the microphone is off" no "$("$WORK/micuse" "$NAME")"
    check "accessibility is already allowed" yes "$(await "Dictify can notice your key and put words where your cursor is, in any app.")"
    press Continue; await "Press it now to check that it works" >/dev/null
    press "middle click"; sleep 0.4
    local since; since=$(date '+%Y-%m-%d %H:%M:%S')
    hold 0.6
    check "the chosen key is noticed" yes "$(await "That works.")"
    check "  and records nothing" 0 "$(logged "$since" "Engine started")"

    press Continue; await "To: Maya" >/dev/null; sleep 0.5
    shot try-waiting
    check "the page waits until macOS has prepared the model" yes "$(await "read this out loud, then let go." 40)"
    hold 0.08
    check "a quick tap is explained" yes "$(await "That was a quick tap. Keep holding while you talk, then let go.")"
    hold 6.5 "$SENTENCE"
    check "the dictation lands" yes "$(await "Word for word, as you said it. Add a Groq key in Settings any time to have it tidied up." 12)"
    local text; text=$(ax value "$NAME"); note "typed: $text"
    check "  with the words that were said" yes "$(echo "$text" | grep -qi "tomorrow" && echo "$text" | grep -qi "notes" && echo yes || echo no)"
    shot try-done
    hold 5 "The second one replaces the first."; sleep 3
    text=$(ax value "$NAME"); note "typed: $text"
    check "a second dictation replaces the first" yes "$(echo "$text" | grep -qi "second" && ! echo "$text" | grep -qi "tomorrow" && echo yes || echo no)"

    press Continue; await "Things to try" >/dev/null; sleep 1
    local frame; frame=$(ax frame "$NAME")
    press "Start using Dictify"
    # Each capture takes about 0.2 s: three of them land inside the reveal.
    for i in 1 2 3; do screencapture -x -R "$(echo "$frame" | tr ' ' ',')" "$WORK/reveal-$i.png"; done
    check "Dictify opens, ready" yes "$(await "Ready to dictate")"
    check "  without asking for an API key" no "$(ax texts "$NAME" | grep -qi "API key" && echo yes || echo no)"
    sleep 1.5; shot home
    check "  exactly where the setup was" "$frame" "$(ax frame "$NAME")"
    check "  in one window" 1 "$(ax windows "$NAME")"
    check "  with the key working" yes "$(key_records)"

    ax select "$NAME" General; sleep 0.8; press "Replay Onboarding"
    check "a replay starts at the first page" yes "$(await "Hold a key, say what you mean, and it lands wherever your cursor is.")"
    press "Set up Dictify"; sleep 1
    check "  and knows what is set up: nothing to download" yes "$(ax enabled "$NAME" Continue)"
    press Continue; sleep 1; press "Not now"; sleep 2
    check "  its microphone page listens" yes "$("$WORK/micuse" "$NAME")"
    ax close "$NAME"; sleep 1.5
    check "closed halfway: the microphone is off" no "$("$WORK/micuse" "$NAME")"
    open "$APP"
    check "  opening Dictify shows Dictify, not the setup" yes "$(await "Ready to dictate")"
    check "  the key works again" yes "$(key_records)"
    check "  still set up" 1 "$(defaults read "$DOMAIN" hasCompletedOnboarding)"
    stop_app
}

leaving() {
    echo "Leaving, resuming and failing"
    use_debug_build; rm -rf "$WORK/data"; give_models
    find_voice_device
    # Without a Dock icon: utilities that quit a Dock app with its last window
    # would end the test where the setup closes.
    local model="transcriptionProvider -string parakeet-tdt-0.6b-v2 showInDock -bool NO"

    # shellcheck disable=SC2086
    launch_fresh $model onboardingStep -int 5 selectedInputDeviceUID -string "$VOICE_UID"
    read -r X Y _ _ <<<"$(ax frame "$NAME")"; POINT="$((X + 695)) $((Y + 400))"
    press "middle click"; sleep 0.5
    stop_app; launch
    check "quit after trying the middle click: it is still the choice" yes "$(await "Press it now" >/dev/null; ax selected "$NAME" | grep -qi "^middle click" && echo yes || echo no)"
    press "control"; sleep 0.5
    check "  another key turns it off again" 0 "$(defaults read "$DOMAIN" middleMouseEnabled)"
    press "middle click"; sleep 0.5

    press Continue; await "read this out loud, then let go." 40 >/dev/null
    # shellcheck disable=SC2086
    "$WORK/trigger" 5 $POINT & local held=$!
    sleep 1.5
    check "try page, key held: it records" yes "$("$WORK/micuse" "$NAME")"
    press Back; sleep 1.5
    check "  back to the page before, key still held: the microphone is off" no "$("$WORK/micuse" "$NAME")"
    wait "$held"; press Continue; sleep 1
    check "  and the try page waits for a new try" yes "$(has "Hold to talk")"

    # shellcheck disable=SC2086
    launch_fresh $model onboardingStep -int 5 middleMouseEnabled -bool YES selectedInputDeviceUID -string "$VOICE_UID"
    press Continue; await "read this out loud, then let go." 40 >/dev/null; sleep 0.5
    # shellcheck disable=SC2086
    "$WORK/trigger" 5 $POINT & held=$!
    sleep 1.5; ax close "$NAME"; sleep 1.5
    check "closed with the key held: the microphone is off" no "$("$WORK/micuse" "$NAME")"
    wait "$held"
    open "$APP"
    check "  opening Dictify goes on with the setup" yes "$(await "read this out loud, then let go.")"
    check "  where the key works" yes "$(key_records)"

    # Offline, the check takes a while and then keeps the key. Without a window
    # App Nap would stretch that while.
    OFFLINE=1
    # shellcheck disable=SC2086
    launch_fresh $model hasCompletedOnboarding -bool YES NSAppSleepDisabled -bool YES selectedInputDeviceUID -string "$VOICE_UID"
    OFFLINE=0
    ax select "$NAME" General; sleep 0.8; press "Replay Onboarding"; sleep 1.5
    press "Set up Dictify"; sleep 1; press Continue; sleep 1
    ax fill "$NAME" "gsk_thisIsNotARealKeyThisIsNotAReal"; sleep 0.3
    press "Save key"; ax close "$NAME"; note "windows right after closing: $(ax windows "$NAME")"
    local on=no; for _ in $(seq 1 24); do sleep 0.5; [ "$("$WORK/micuse" "$NAME")" = yes ] && on=yes; done
    check "closed while a key is checked: the microphone stays off" no "$on"

    # The microphone the user chose, gone while they come back to Dictify.
    "$WORK/tempmic" dictify.test.microphone "${VOICE_UID:-BuiltInMicrophoneDevice}" >/dev/null & TEMPMIC=$!
    sleep 1.5
    # shellcheck disable=SC2086
    launch_fresh $model hasCompletedOnboarding -bool YES selectedInputDeviceUID -string dictify.test.microphone
    ax select "$NAME" General; sleep 1
    kill "$TEMPMIC"; wait "$TEMPMIC" 2>/dev/null; TEMPMIC=""
    osascript -e 'tell application "Finder" to activate'; sleep 1; open "$APP"; sleep 1.5
    check "the chosen microphone was gone for a moment: it is still chosen" dictify.test.microphone "$(defaults read "$DOMAIN" selectedInputDeviceUID)"

    stop_app
}

failing() {
    echo "Models that fail, and downloads that are not the setup's"
    use_debug_build; rm -rf "$WORK/data"; give_models
    local model="transcriptionProvider -string parakeet-tdt-0.6b-v2 showInDock -bool NO"

    # A model with all its files, one of them damaged. Not a CoreML file: CoreML
    # itself crashes on those.
    local folder="$WORK/data/SpeechModels/parakeet-tdt-0.6b-v2"
    mv "$folder/parakeet_vocab.json" "$WORK/data/vocabulary.json"; echo damaged >"$folder/parakeet_vocab.json"
    local since; since=$(date '+%Y-%m-%d %H:%M:%S')
    # shellcheck disable=SC2086
    launch_fresh $model onboardingStep -int 5
    press Continue
    check "a model that does not load: the page says so" yes "$(await "The speech model is not ready." 15)"
    sleep 5; shot load-failed
    local tries; tries=$(logged "$since" "Speech model load failed"); note "failed loads: $tries"
    check "  and does not try over and over" yes "$([ "$tries" -ge 1 ] && [ "$tries" -le 2 ] && echo yes || echo "$tries times")"
    mv "$WORK/data/vocabulary.json" "$folder/parakeet_vocab.json"; press "Try again"
    check "  Try again loads it, now that it is whole" yes "$(await "read this out loud, then let go." 40)"

    # A download from the settings is the user's own.
    stop_app; rm -rf "$WORK/data"
    # shellcheck disable=SC2086
    launch_fresh $model hasCompletedOnboarding -bool YES
    press Download; sleep 3
    ax select "$NAME" General; sleep 0.8; press "Replay Onboarding"; sleep 1.5
    press "Set up Dictify"; sleep 1; press Continue; sleep 1
    check "a download from the settings shows in the setup" yes "$(has "Downloading your speech model")"
    press Back; sleep 1; press "In the cloud"; sleep 0.3; press Continue; sleep 3
    local before; before=$(model_kb); sleep 3
    check "  and choosing the cloud leaves it running" yes "$([ "${before:-0}" -gt 100 ] && [ "$(model_kb)" -ge "$before" ] && echo yes || echo "${before:-0} KB")"
    stop_app
}

for part in $PARTS; do
    case "$part" in
        new-user) new_user ;;
        looks) looks ;;
        dictation) dictation ;;
        leaving) leaving ;;
        failing) failing ;;
        *) die "unknown part: $part" ;;
    esac
    echo
done
[ "$fail" = 0 ] && echo "PASS - $pass checks" || echo "FAIL - $fail of $((pass + fail)) checks failed"
echo "Report and screenshots: $WORK"
exit "$((fail > 0))"
