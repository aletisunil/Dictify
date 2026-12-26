# Dictify

Hold `fn`, speak, get polished text anywhere on macOS.

Dictify is a native macOS app that turns speech into clean, punctuated text and inserts it directly into whatever app you're focused on. It transcribes on your Mac with Parakeet, or in the cloud with Whisper on Groq. With a Groq key, GPT-OSS also strips fillers, resolves backtracks, and tidies the punctuation.

![Dictify](screenshots/home.png)


## Features

### Voice-activated dictation

Hold `fn` (or any shortcut you prefer) to record. Release to transcribe and insert. A minimal floating indicator at the bottom of the screen shows recording state and elapsed time - no windows to focus, no modes to switch. The audio engine is prewarmed at launch, so recording starts the instant you press the key.

[![Watch the demo](https://img.youtube.com/vi/uoDtB8owK8Q/maxresdefault.jpg)](https://youtu.be/uoDtB8owK8Q)

### On your Mac, or in the cloud

- **On this Mac** - Parakeet runs on your Mac, offline and without an account. Your audio never leaves it. One download of about 500 MB, for English or for 25 European languages. Needs Apple silicon.
- **In the cloud** - Whisper runs on Groq. Nothing to download, and it covers many more languages. Needs internet and a free Groq key.

The first launch asks which one you want. You can change it at any time in the **Transcription** tab.

### AI refinement that matches where you're typing

Groq GPT-OSS cleans up what you actually said: removes "um" / "uh" / "like", resolves self-corrections ("meet at 2, actually 3" → "meet at 3"), and adds punctuation. Pick **Quality** (`openai/gpt-oss-120b`, best cleanup) or **Fast** (`openai/gpt-oss-20b`, lower latency).

With **Match tone to the app** on, Dictify tells the model which app you're dictating into so the register fits - polished for email and docs, casual for chat, literal for code editors. Web apps in a browser stay neutral.

![General settings](screenshots/general1.png)

### One home for everything

Home, history, dictionary, snippets, and settings all live in a single main window with a sidebar. The Home tab shows live stats - session and total words with words-per-minute, current streak, active days, total speaking time, peak hour, busiest day, an estimate of time saved versus typing, and a GitHub-style contribution graph of your daily activity. Close the window whenever you like; the global hotkey keeps working in the background, and a menu bar icon is always there for a quick reopen or quit.

### History with before/after diffs

Every dictation is saved locally, grouped by day, and searchable across both the raw and refined text. Click a refined entry to see exactly what the AI changed as a word-level diff, edit a transcription in place, or copy it with one click.

![History](screenshots/history.png)

### Snippets with categories

Spoken triggers that expand to full text blocks. Organize them by category (email, contact, general, …) and use built-in variables like `{{date}}`, `{{time}}`, and `{{clipboard}}`.

![Snippets](screenshots/snippets.png)

### Personal dictionary

Teach Dictify your custom terms, names, brands, and acronyms. They're injected into the Whisper prompt to bias recognition, and GPT-OSS uses them to fix clear sound-alikes during refinement.

![Dictionary](screenshots/dictionary.png)

### Bring your own Groq key

The key is optional with a model on your Mac: without it, your words are typed as you said them. Paste it once - Dictify stores it in the macOS Keychain and verifies it with a one-click **Test Connection**. The models in use are shown right in the API tab.

![API settings](screenshots/api.png)

### The rest

- **Pause media while dictating** - currently-playing audio/video is paused when you start dictating and resumed after, so your music never bleeds into a recording.
- **Direct text insertion** - uses macOS Accessibility APIs to type into any text field; falls back to a paste where that is not possible.
- **Nothing is ever lost** - if a dictation cannot reach a text box (nothing editable is focused, a password field, a blocked keystroke), it is left on the clipboard so `⌘V` has it, for five minutes. The copy is marked concealed, so clipboard managers skip it, and your own clipboard comes back when the five minutes are up.
- **Configurable activation** - choose `fn`, record any custom key/combo, or enable the middle-mouse button as an extra trigger. Adjust the tap-vs-hold threshold to taste.
- **Microphone selection** - pick which input device Dictify records from, or follow the system default.
- **Appearance** - follow the system look, or force Light (Dictify's cream palette) / Dark.
- **Diagnostics & log sharing** - something went wrong? Copy or email recent logs to the developer with one click. Logs are redacted - no API keys or dictated text are ever included.
- **Sound effects & visual feedback** - optional start/stop tones and an elapsed-time readout on the floating indicator.
- **Optional Dock presence** - run as a menu-bar-only app or show in the Dock, your call.
- **Launch at login** - one toggle, handled via `SMAppService`.
- **Guided onboarding** - the first launch sets up your speech model, permissions and key, and ends with a real dictation. Quit halfway and it continues on the same page; replay it anytime from General settings.
- **Local-first storage** - dictionary, snippets, and history live on your Mac in `~/Library/Application Support/Dictify/`.
- **Keychain-encrypted API key** - your Groq API key never touches disk in plaintext.

![System settings](screenshots/general2.png)

## Requirements

- macOS 14 (Sonoma) or later
- For transcription on your Mac: Apple silicon and about 500 MB of free space
- For transcription in the cloud, and for AI refinement: a [Groq API key](https://console.groq.com/keys) - the free tier is enough for typical personal use
- **Microphone** and **Accessibility** permissions (Dictify walks you through both on first launch). macOS 27.3 calls the second one **System & App Protection Override**: click **+** below the list, choose Dictify, then **Override System Protections**

## Install

**Option 1 - Homebrew (recommended)**

```bash
brew tap aletisunil/tap
brew install --cask dictify
```

After tapping once, `brew install dictify` works too, and `brew upgrade --cask dictify` keeps it current.

**Option 2 - Download the signed DMG**

Grab the latest `Dictify.dmg` from the [Releases page](../../releases), drag the app to `/Applications`, and launch.

**Option 3 - Build from source**

Open `Dictify.xcodeproj` in Xcode 26 and press ⌘R for the fastest feedback loop.

Or from the command line:

```bash
scripts/build-debug.sh
```

This builds a signed app, which the `scripts/verify-*.sh` end-to-end checks need. It uses the project's Apple Development certificate. Without that certificate, build unsigned:

```bash
xcodebuild -project Dictify.xcodeproj -scheme Dictify -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

macOS treats each unsigned build with changed code as a new app, so it asks for the permissions again. Releases are deliberately linked with the macOS 26 SDK for the current system window and navigation styling, while the deployment target remains macOS 14. The release pipeline (signing, notarization, DMG packaging) is automated in [`.github/workflows/release.yml`](.github/workflows/release.yml) and driven by the scripts in [`scripts/`](scripts/).

## Configuration

1. Launch Dictify - the setup covers the speech model, the permissions, your activation key and a first dictation.
2. (Optional) If you skipped the Groq key, add it in the **API** tab and hit **Test Connection** to confirm. The key is stored in the macOS Keychain.
3. (Optional) Under **General**, pick your activation key, tap/hold threshold, refinement model, and whether the tone should match the app you're dictating into.
4. (Optional) Under **Dictionary**, add custom terms, names, or acronyms Dictify should bias toward.
5. (Optional) Under **Snippets**, create spoken triggers that expand to longer text.
6. Close the window (the app keeps running) and hold `fn` to start talking.

## Privacy

What leaves your Mac depends on what you choose:

- **Model on this Mac** - your audio stays on your Mac.
- **Model in the cloud** - your recorded audio goes to [Groq's API](https://groq.com/privacy-policy/) for transcription.
- **AI refinement**, with a Groq key - the transcribed text and a little of the text around your cursor go to Groq.

Apart from that, Dictify only downloads the speech model and looks for app updates. There is no analytics and no telemetry. The app ships a privacy manifest declaring exactly what system APIs it touches and why.

Your Groq API key is stored encrypted in the macOS Keychain and sent only to Groq. Your dictionary, snippets, and transcription history are stored as plain JSON under `~/Library/Application Support/Dictify/` - local to your Mac.

Diagnostic logs stay on your Mac unless you explicitly choose to share them, and are redacted to strip API keys and dictated text before they leave the app.

## License

[MIT](LICENSE) © Sunil Aleti
