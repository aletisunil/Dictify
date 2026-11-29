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

    /// Experimental: use a paired VoiceStick (ESP32) as a trigger and microphone.
    var stickEnabled: Bool {
        // Off by default: the feature is Experimental, and enabling it asks
        // for Bluetooth permission. A user with no VoiceStick should never
        // see that prompt, so turning it on is a deliberate act.
        get { defaults.object(forKey: "stickEnabled") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "stickEnabled") }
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

    /// Core Audio UID of the preferred microphone. Empty string means "follow
    /// the macOS system default input device".
    var selectedInputDeviceUID: String {
        get { defaults.string(forKey: "selectedInputDeviceUID") ?? "" }
        set { defaults.set(newValue, forKey: "selectedInputDeviceUID") }
    }
}
