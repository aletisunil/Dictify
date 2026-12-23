import Foundation
import SwiftUI
import Combine

enum PipelineState: Equatable {
    case idle
    case recording
    case transcribing
    case refining
    case inserting
    case error(String)

    var isProcessing: Bool {
        switch self {
        case .transcribing, .refining, .inserting: return true
        default: return false
        }
    }

    var statusLabel: String {
        switch self {
        case .idle: return ""
        case .recording: return "Listening..."
        case .transcribing: return "Transcribing..."
        case .refining: return "Refining..."
        case .inserting: return "Inserting..."
        case .error(let msg): return msg
        }
    }
}

/// Whether a dictation started now could be transcribed, and if not, what is
/// missing.
enum DictationReadiness: Equatable {
    case ready
    /// The cloud model is chosen and there is no Groq key.
    case needsAPIKey
    /// A local model is chosen and is still on its way.
    case modelDownloading
    /// A local model is chosen and is not on this Mac.
    case modelMissing
}

@MainActor
final class AppState: ObservableObject {
    @Published var pipelineState: PipelineState = .idle {
        didSet {
            if case .error(let message) = pipelineState {
                Log.pipeline.error("Pipeline entered error state: \(message, privacy: .public)")
            }
        }
    }
    @Published var audioLevels: [Float] = Array(repeating: 0, count: 15)
    @Published var recordingElapsed: TimeInterval = 0
    @Published private(set) var hasAPIKeyConfigured = false {
        didSet { refreshReadiness() }
    }
    @Published private(set) var readiness: DictationReadiness = .needsAPIKey
    /// True when the app has been onboarded but a required permission is missing
    /// (e.g. macOS revoked Accessibility). Drives the in-popover re-grant banner.
    @Published var permissionReGrantNeeded = false

    // MARK: VoiceStick (experimental)

    /// Live state of the Bluetooth push-to-talk device, mirrored for the
    /// Experimental settings page. Written only by AppDelegate.
    @Published var stickState: StickLink.State = .stopped
    @Published var stickFirmware: String?
    @Published var stickAudioSummary: String?
    @Published var stickBatteryPercent: Int?
    @Published var stickCharging = false

    var dictionaryStore: DictionaryStore? {
        didSet {
            dictionaryStoreCancellable = dictionaryStore?.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    private var dictionaryStoreCancellable: AnyCancellable?

    var snippetStore: SnippetStore? {
        didSet {
            snippetStoreCancellable = snippetStore?.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    private var snippetStoreCancellable: AnyCancellable?

    var statsStore: StatsStore? {
        didSet {
            statsStoreCancellable = statsStore?.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    private var statsStoreCancellable: AnyCancellable?

    var historyStore: HistoryStore? {
        didSet {
            historyStoreCancellable = historyStore?.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    private var historyStoreCancellable: AnyCancellable?

    /// Set once at launch. Not forwarded through `objectWillChange`: download
    /// progress would re-render every view that observes AppState. The pages
    /// that show them observe them directly. Only what changes `readiness`
    /// gets through.
    var speechModels: SpeechModelManager? {
        didSet {
            speechModelsCancellable = speechModels?.objectWillChange
                .map { _ in }
                .merge(with: NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in })
                .receive(on: RunLoop.main)
                .sink { [weak self] in MainActor.assumeIsolated { self?.refreshReadiness() } }
            refreshReadiness()
        }
    }
    private var speechModelsCancellable: AnyCancellable?
    var trainingDataStore: TrainingDataStore?

    var keychainManager: KeychainManager? {
        didSet {
            hasAPIKeyConfigured = keychainManager?.hasStoredAPIKeyHint == true
        }
    }

    let settings = DictifySettings()

    func refreshAPIKeyStatus() {
        hasAPIKeyConfigured = keychainManager?.refreshStoredAPIKeyHint() == true
    }

    func refreshAPIKeyStatusFromStoredHint() {
        hasAPIKeyConfigured = keychainManager?.hasStoredAPIKeyHint == true
    }

    private func refreshReadiness() {
        let now: DictationReadiness
        if let model = settings.transcriptionProvider.parakeetModel {
            switch speechModels?.state(of: model) {
            case .installed: now = .ready
            case .downloading: now = .modelDownloading
            default: now = .modelMissing
            }
        } else {
            now = hasAPIKeyConfigured ? .ready : .needsAPIKey
        }
        if now != readiness { readiness = now }
    }

    func playSound(_ name: String) {
        guard settings.soundEffectsEnabled else { return }
        NSSound(named: name)?.play()
    }
}
