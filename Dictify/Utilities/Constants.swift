import Foundation

enum Constants {
    static let appName = "Dictify"
    static let bundleIdentifier = "com.dictify.app"

    enum API {
        static let baseURL = "https://api.groq.com/openai/v1"
        static let transcriptionEndpoint = "\(baseURL)/audio/transcriptions"
        static let chatCompletionEndpoint = "\(baseURL)/chat/completions"
        static let modelsEndpoint = "\(baseURL)/models"
        static let whisperModel = "whisper-large-v3-turbo"
        static let gptOssModelQuality = "openai/gpt-oss-120b"
        static let gptOssModelFast = "openai/gpt-oss-20b"
        static let whisperPromptMaxTokens = 200
    }

    enum Audio {
        static let sampleRate: Double = 16000
        static let channels: UInt32 = 1
        static let minRecordingDuration: TimeInterval = 0.5
        /// Peak level below which a capture counts as digital silence: the
        /// source delivered no signal at all. -100 dBFS, under one step of
        /// 16-bit audio; a live microphone's own noise is far above it.
        static let digitalSilencePeak: Float = 0.00001
        /// Hard cap on a single dictation; capture auto-stops and transcribes.
        /// 5 min of 16 kHz 16-bit mono WAV is ~9.6 MB, well under Groq's
        /// 25 MB upload limit.
        static let maxRecordingDuration: TimeInterval = 300
        /// How long before the cap the indicator switches to a countdown.
        static let recordingCapWarningLead: TimeInterval = 10
        /// Default only. Overridable via `DictifySettings.tapHoldThreshold`.
        static let tapHoldThreshold: TimeInterval = 0.2
    }

    enum Clipboard {
        /// How long a dictation that could not be inserted stays on the
        /// clipboard for the user to paste by hand. Long enough to switch to
        /// the right field and press ⌘V, short enough that a transcription is
        /// not still sitting there much later. Also the hard ceiling on any
        /// Dictify pasteboard write; see `PasteboardStash`.
        static let parkDuration: TimeInterval = 5 * 60
    }

    enum Keychain {
        static var service: String {
            #if DEBUG
            // Lets an E2E run use its own Keychain item and leave the
            // developer's Groq key alone: -debugKeychainService <name>.
            if let own = UserDefaults.standard.string(forKey: "debugKeychainService") { return own }
            #endif
            return "com.dictify.api"
        }
        static let apiKeyAccount = "groq-api-key"
        static let hasAPIKeyDefaultsKey = "dictify.hasAPIKey"
    }

    enum Storage {
        static var appSupportDirectory: URL {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            // Debug builds use a separate folder so running from Xcode never
            // reads or overwrites the installed release's dictionary/snippets/
            // history. The app isn't sandboxed, so both share the same bundle id
            // and would otherwise clobber each other's data.
            #if DEBUG
            // Lets an E2E run start with no data and no models, as a new user
            // does: -debugDataDirectory <path>.
            if let own = UserDefaults.standard.string(forKey: "debugDataDirectory") {
                return URL(fileURLWithPath: own, isDirectory: true)
            }
            return appSupport.appendingPathComponent("Dictify-Debug")
            #else
            return appSupport.appendingPathComponent("Dictify")
            #endif
        }
        static var dictionaryFileURL: URL { appSupportDirectory.appendingPathComponent("dictionary.json") }
        static var snippetsFileURL: URL { appSupportDirectory.appendingPathComponent("snippets.json") }
        static var historyFileURL: URL { appSupportDirectory.appendingPathComponent("history.json") }
        static var statsFileURL: URL { appSupportDirectory.appendingPathComponent("stats.json") }
        /// Downloaded local speech models, one folder per model.
        static var speechModelsDirectory: URL { appSupportDirectory.appendingPathComponent("SpeechModels", isDirectory: true) }
        /// Training data: one folder per recording under `samples/`.
        static var trainingDataDirectory: URL { appSupportDirectory.appendingPathComponent("TrainingData", isDirectory: true) }
    }

    enum Diagnostics {
        /// How far back to read unified-log entries when building a shareable bundle.
        static let captureWindow: TimeInterval = 30 * 60
        /// Hard ceiling on collected entries — keeps OSLogStore reads fast and
        /// bundles email-sized even if logging is chatty.
        static let maxEntries = 2000
        /// Per-line character cap applied during redaction — backstop against a
        /// stray large payload (e.g. an accidental transcript dump) bloating a bundle.
        static let maxLineLength = 2000
        /// Developer support address used by the "Email Logs" action.
        static let supportEmail = "iam@sunilaleti.dev"
    }

    enum UI {
        static let indicatorWidth: CGFloat = 176
        static let indicatorHeight: CGFloat = 42
        static let indicatorCornerRadius: CGFloat = 21
        static let maxHistoryItems = 500
        /// UserDefaults key backing the System/Light/Dark appearance picker.
        static let appearancePreferenceKey = "appearancePreference"
    }
}
