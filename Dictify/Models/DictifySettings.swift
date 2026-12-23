import Foundation

/// Plain-UserDefaults wrapper for non-view callers (AppDelegate, pipeline, AppState).
/// Views bind to the same keys via `@AppStorage` directly — nesting `@AppStorage`
/// inside an `ObservableObject` caused overlapping publishes when the same key
/// was observed from multiple instances, producing SwiftUI's "Publishing changes
/// from within view updates" warning.
@MainActor
final class DictifySettings {
    private let defaults = UserDefaults.standard

    var activationKey: String {
        get { defaults.string(forKey: "activationKey") ?? "fn" }
        set { defaults.set(newValue, forKey: "activationKey") }
    }

    var refinementEnabled: Bool {
        get { defaults.object(forKey: "refinementEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "refinementEnabled") }
    }

    /// Shows the Experimental and Training Data pages, and lets the features
    /// on them run. Off, `stickEnabled` and `trainingDataCollectionEnabled`
    /// read as off whatever their own toggles say: a feature must not keep
    /// running with its controls out of sight. Their stored values are kept
    /// for when this is turned on again.
    var experimentalFeaturesEnabled: Bool {
        get { defaults.object(forKey: Keys.experimentalFeaturesEnabled) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.experimentalFeaturesEnabled) }
    }

    /// The features are older than the switch above. Someone who already uses
    /// one gets the switch turned on, so an update does not stop it. Does
    /// nothing once the switch has a value.
    func keepExperimentalFeaturesInUse() {
        guard defaults.object(forKey: Keys.experimentalFeaturesEnabled) == nil else { return }
        let inUse = [Keys.stickEnabled, Keys.trainingDataCollectionEnabled]
            .contains { defaults.object(forKey: $0) as? Bool == true }
        if inUse { experimentalFeaturesEnabled = true }
    }

    /// Experimental: use a paired VoiceStick (ESP32) as a trigger and microphone.
    var stickEnabled: Bool {
        // Off by default: the feature is Experimental, and enabling it asks
        // for Bluetooth permission. A user with no VoiceStick should never
        // see that prompt, so turning it on is a deliberate act.
        get { experimentalFeaturesEnabled && defaults.object(forKey: Keys.stickEnabled) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.stickEnabled) }
    }

    var launchAtLogin: Bool {
        get { defaults.bool(forKey: "launchAtLogin") }
        set { defaults.set(newValue, forKey: "launchAtLogin") }
    }

    var soundEffectsEnabled: Bool {
        get { defaults.object(forKey: "soundEffectsEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "soundEffectsEnabled") }
    }

    var pauseMediaDuringDictation: Bool {
        get { defaults.object(forKey: "pauseMediaDuringDictation") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "pauseMediaDuringDictation") }
    }

    var showElapsedTime: Bool {
        get { defaults.object(forKey: "showElapsedTime") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showElapsedTime") }
    }

    var tapHoldThreshold: Double {
        get { defaults.object(forKey: "tapHoldThreshold") as? Double ?? 0.2 }
        set { defaults.set(newValue, forKey: "tapHoldThreshold") }
    }

    var showInDock: Bool {
        get { defaults.object(forKey: "showInDock") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showInDock") }
    }

    var hasCompletedOnboarding: Bool {
        get { defaults.bool(forKey: "hasCompletedOnboarding") }
        set { defaults.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    /// The setup page a new user is on. Nil before the setup starts and after
    /// it is finished, so it also tells an unfinished setup from a lost
    /// `hasCompletedOnboarding`.
    var onboardingStep: Int? {
        get { defaults.object(forKey: "onboardingStep") as? Int }
        set { defaults.set(newValue, forKey: "onboardingStep") }
    }

    /// Dictate with the middle mouse button as well as the activation key.
    var middleMouseEnabled: Bool {
        get { defaults.bool(forKey: KeyMonitor.middleMouseEnabledKey) }
        set { defaults.set(newValue, forKey: KeyMonitor.middleMouseEnabledKey) }
    }

    /// `middleMouseEnabled` as it was before the first-run setup, which turns it
    /// on to try it out. Means something only while `onboardingStep` is set.
    var middleMouseEnabledBeforeSetup: Bool? {
        get { defaults.object(forKey: "middleMouseEnabledBeforeSetup") as? Bool }
        set { defaults.set(newValue, forKey: "middleMouseEnabledBeforeSetup") }
    }

    /// "quality" (openai/gpt-oss-120b) or "fast" (openai/gpt-oss-20b).
    var refinementSpeedMode: String {
        get { defaults.string(forKey: "refinementSpeedMode") ?? "quality" }
        set { defaults.set(newValue, forKey: "refinementSpeedMode") }
    }

    /// When on, the frontmost app's name and, in a browser, the page's host are
    /// passed to refinement so the LLM matches that target's register (email
    /// vs chat vs code).
    var appAwareToneEnabled: Bool {
        get { defaults.object(forKey: "appAwareToneEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "appAwareToneEnabled") }
    }

    /// When on, the text around the cursor in the focused field is sent with
    /// the transcript so refinement can continue it (capitalization, names,
    /// style). Never read from secure fields or terminals.
    var fieldContextEnabled: Bool {
        get { defaults.object(forKey: "fieldContextEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "fieldContextEnabled") }
    }

    /// When on, Dictify watches the field briefly after inserting and, when
    /// the user corrects a misheard name or term, adds it to the dictionary.
    /// Everything stays on the Mac; only the learned term joins the dictionary.
    var learnFromCorrectionsEnabled: Bool {
        get { defaults.object(forKey: "learnFromCorrectionsEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "learnFromCorrectionsEnabled") }
    }

    /// The model that transcribes every dictation. A local model counts only
    /// once it is downloaded; until then the pipeline reports it missing
    /// rather than sending the audio to the cloud.
    var transcriptionProvider: TranscriptionProvider {
        get { storedTranscriptionProvider ?? .default }
        set { defaults.set(newValue.rawValue, forKey: Keys.transcriptionProvider) }
    }

    /// The model the user chose, or nil when none was ever chosen.
    var storedTranscriptionProvider: TranscriptionProvider? {
        defaults.string(forKey: Keys.transcriptionProvider).flatMap(TranscriptionProvider.init(rawValue:))
    }

    /// Training mode, an experimental setting. When on, every dictation is
    /// also transcribed by each other available model, and the audio, what
    /// each model heard, the refinement and the timings are kept on this
    /// Mac. Off by default: it stores your voice, so turning it on is a
    /// deliberate act.
    var trainingDataCollectionEnabled: Bool {
        get { experimentalFeaturesEnabled && defaults.object(forKey: Keys.trainingDataCollectionEnabled) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.trainingDataCollectionEnabled) }
    }

    /// UserDefaults keys shared with the views' `@AppStorage` bindings.
    enum Keys {
        static let transcriptionProvider = "transcriptionProvider"
        static let experimentalFeaturesEnabled = "experimentalFeaturesEnabled"
        static let stickEnabled = "stickEnabled"
        static let trainingDataCollectionEnabled = "trainingDataCollectionEnabled"
    }

    /// Core Audio UID of the preferred microphone. Empty string means "follow
    /// the macOS system default input device".
    var selectedInputDeviceUID: String {
        get { defaults.string(forKey: "selectedInputDeviceUID") ?? "" }
        set { defaults.set(newValue, forKey: "selectedInputDeviceUID") }
    }
}
