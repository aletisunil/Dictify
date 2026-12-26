import AppKit
import Combine
import LocalASR

/// The state and the actions behind the first-run setup. Every choice is
/// applied for real as the user makes it, so leaving at any point keeps what
/// was already done, and the setup continues on the same page next time.
@MainActor
final class OnboardingFlow: ObservableObject {
    enum Step: Int, CaseIterable {
        case welcome, engine, refinement, microphone, accessibility, key, tryIt, done
    }

    enum Engine { case local, cloud }

    enum KeyChoice: String, CaseIterable {
        case fn, control, option, middleClick
    }

    /// Where the local model is on its way to being usable.
    enum ModelStatus: Equatable {
        case notStarted
        case downloading(Double)
        /// Downloaded; macOS prepares it for this Mac, once.
        case preparing(Double)
        case ready
        case failed(String)
    }

    enum TryPhase: Equatable {
        case idle, listening, writing, done
        case tooShort, nothingHeard
        case failed(String)
    }

    @Published private(set) var step: Step
    @Published var engine: Engine
    @Published private(set) var modelStatus: ModelStatus = .notStarted
    /// True once this setup started a download, so a model that was already
    /// there is not announced.
    @Published private(set) var startedDownload = false
    /// False when the download was already running, started in the settings.
    private var ownsDownload = false

    @Published var apiKey = "" { didSet { if apiKey != oldValue { apiKeyProblem = nil } } }
    @Published private(set) var apiKeyProblem: String?
    @Published private(set) var isCheckingKey = false
    @Published private(set) var hasSavedKey: Bool

    @Published private(set) var microphoneGranted: Bool
    @Published private(set) var microphoneDenied: Bool
    @Published private(set) var accessibilityGranted: Bool
    @Published private(set) var accessibilityLimited = false
    @Published private(set) var askedForAccessibility = false
    @Published private(set) var microphoneUID: String

    @Published private(set) var keyChoice: KeyChoice?
    @Published private(set) var isKeyDown = false
    @Published private(set) var keyWorked = false

    @Published private(set) var tryPhase: TryPhase = .idle
    @Published var typed = ""
    /// How strongly the line swings during the try-out dictation, 0...1.
    @Published private(set) var dictationVoice: CGFloat = 0
    /// Bumped to put the cursor back in the try-out field.
    @Published private(set) var focusRequest = 0

    @Published private(set) var opensAtLogin = LoginItem.isEnabled

    let meter = MicrophoneMeter()
    let models: SpeechModelManager
    /// The local model that fits this Mac's languages.
    let localProvider: TranscriptionProvider

    private let appState: AppState
    private let permissions: PermissionManager
    private let isReplay: Bool
    private let setHotkey: (Bool) -> Void
    private let onFinish: () -> Void

    private var settings: DictifySettings { appState.settings }
    private var cancellables = Set<AnyCancellable>()
    private var downloadTask: Task<Void, Never>?
    private var landingTask: Task<Void, Never>?
    private var hotkeyIsOn = false
    private var hasLeft = false
    private var dictationVoiceLevel = VoiceLevel()
    /// Whether the current try-out dictation got as far as transcribing. A tap
    /// that was too short goes straight back to idle.
    private var reachedTranscription = false
    /// Middle click can be on next to a key. Trying it out here must not leave
    /// it on when the user settles on a key after all.
    private let middleClickWasOn: Bool
    /// Reports the activation key without recording anything.
    private lazy var keyTester = KeyMonitor(
        onRecordingStart: { [weak self] _ in
            self?.isKeyDown = true
            self?.keyWorked = true
        },
        onRecordingStop: { [weak self] in self?.isKeyDown = false },
        onRecordingCancel: { [weak self] in self?.isKeyDown = false }
    )

    /// - Parameter setHotkey: turns the app's real dictation trigger on or off.
    init(
        appState: AppState,
        models: SpeechModelManager,
        permissions: PermissionManager,
        setHotkey: @escaping (Bool) -> Void,
        onFinish: @escaping () -> Void
    ) {
        self.appState = appState
        self.models = models
        self.permissions = permissions
        self.setHotkey = setHotkey
        self.onFinish = onFinish

        let settings = appState.settings
        isReplay = settings.hasCompletedOnboarding
        let languages = Locale.preferredLanguages
        let stored = settings.storedTranscriptionProvider
        localProvider = stored.flatMap { $0.isLocal ? $0 : nil } ?? .local(forLanguages: languages)
        if !models.isSupported {
            engine = .cloud
        } else if let stored {
            engine = stored.isLocal ? .local : .cloud
        } else if appState.hasAPIKeyConfigured {
            // Set up before local models existed, and never changed since.
            engine = .cloud
        } else {
            engine = TranscriptionProvider.localModelsSupport(languages: languages) ? .local : .cloud
        }

        step = isReplay ? .welcome : settings.onboardingStep.flatMap(Step.init(rawValue:)) ?? .welcome
        hasSavedKey = appState.hasAPIKeyConfigured
        microphoneGranted = permissions.microphoneGranted
        microphoneDenied = permissions.microphoneDenied
        accessibilityGranted = permissions.accessibilityGranted
        microphoneUID = settings.selectedInputDeviceUID
        let isResuming = !isReplay && settings.onboardingStep != nil
        middleClickWasOn = (isResuming ? settings.middleMouseEnabledBeforeSetup : nil) ?? settings.middleMouseEnabled
        if !isReplay { settings.middleMouseEnabledBeforeSetup = middleClickWasOn }
        // On now but not before: it was chosen before the setup was left.
        keyChoice = settings.middleMouseEnabled && !middleClickWasOn ? .middleClick : KeyChoice(rawValue: settings.activationKey)

        observe()
        // Continuing a setup that was left while the model was on its way.
        if step.rawValue > Step.engine.rawValue { applyEngine() }
        stepChanged()
    }

    private func observe() {
        appState.$hasAPIKeyConfigured.assign(to: &$hasSavedKey)
        permissions.$microphoneDenied.assign(to: &$microphoneDenied)
        permissions.$microphoneGranted
            .removeDuplicates()
            .sink { [weak self] granted in
                guard let self else { return }
                self.microphoneGranted = granted
                self.updateMeter()
            }
            .store(in: &cancellables)
        permissions.$accessibilityLimited.assign(to: &$accessibilityLimited)
        permissions.$accessibilityGranted
            .removeDuplicates()
            .sink { [weak self] granted in self?.accessibilityChanged(granted) }
            .store(in: &cancellables)
        // Published before the change is stored, hence the hop.
        models.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refreshModelStatus() } }
            .store(in: &cancellables)
        appState.$pipelineState
            .dropFirst()
            .sink { [weak self] state in self?.pipelineChanged(to: state) }
            .store(in: &cancellables)
        appState.meter.$levels
            .sink { [weak self] levels in self?.receiveDictationLevels(levels) }
            .store(in: &cancellables)
        refreshModelStatus()
    }

    // MARK: - Moving between pages

    func go(to newStep: Step) {
        // A Groq key can still be on its way to a check when the window closes.
        guard newStep != step, !hasLeft else { return }
        withMotionAnimation(.easeOut(duration: 0.35)) { step = newStep }
        stepChanged()
    }

    func goBack() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        go(to: previous)
    }

    func goForward() {
        guard let next = Step(rawValue: step.rawValue + 1) else { return }
        go(to: next)
    }

    private func stepChanged() {
        if !isReplay { settings.onboardingStep = step.rawValue }
        permissions.checkAll()
        updateMeter()
        updateKeyTester()
        updateHotkey()
        if step == .tryIt { focusRequest += 1 }
    }

    /// The window closed. Lets go of the microphone and of every key monitor.
    /// A running download goes on.
    func leave() {
        hasLeft = true
        cancellables.removeAll()
        downloadTask?.cancel()
        landingTask?.cancel()
        permissions.stopPollingAccessibility()
        permissions.stopPollingMicrophone()
        meter.stop()
        keyTester.invalidate()
        if hotkeyIsOn { setHotkey(false) }
        hotkeyIsOn = false
    }

    func finish() {
        permissions.checkAll()
        guard permissions.microphoneGranted else { return go(to: .microphone) }
        guard permissions.accessibilityGranted else { return go(to: .accessibility) }
        settings.onboardingStep = nil
        settings.hasCompletedOnboarding = true
        onFinish()
    }

    // MARK: - Speech model

    var isLocalSupported: Bool { models.isSupported }

    func confirmEngine() {
        applyEngine()
        goForward()
    }

    private func applyEngine() {
        settings.transcriptionProvider = engine == .local ? localProvider : .whisperLargeV3Turbo
        if engine == .local {
            startDownload()
        } else if ownsDownload, let model = localProvider.parakeetModel {
            // Only a download this setup started: one from the settings page
            // is the user's own.
            downloadTask?.cancel()
            startedDownload = false
            ownsDownload = false
            models.cancelDownload(model)
        }
        models.prepareForCurrentSettings()
    }

    func startDownload() {
        guard let model = localProvider.parakeetModel, !models.isInstalled(model) else { return }
        startedDownload = true
        if case .downloading = models.state(of: model) {} else { ownsDownload = true }
        downloadTask?.cancel()
        downloadTask = Task { [models] in
            // A download that was just cancelled is still deleting its files.
            while models.state(of: model) == .removing {
                guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
            }
            models.download(model)
        }
    }

    private func refreshModelStatus() {
        guard let model = localProvider.parakeetModel else { return }
        let status: ModelStatus
        switch models.state(of: model) {
        case .notDownloaded, .removing: status = .notStarted
        case .downloading(let fraction, let detail):
            status = detail == SpeechModelManager.ModelState.optimizingDetail ? .preparing(fraction) : .downloading(fraction)
        case .failed(let message): status = .failed(message)
        // Loading before the setting is this model only happens on the way to
        // it; a model that is not loading loads on its first dictation.
        case .installed: status = models.loading.contains(model) ? .preparing(1) : .ready
        }
        guard status != modelStatus else { return }
        modelStatus = status
        updateHotkey()
    }

    /// What stops a dictation now, if anything does.
    var canDictate: Bool {
        engine == .local ? modelStatus == .ready : hasSavedKey
    }

    // MARK: - Groq key

    var canSaveKey: Bool { !isCheckingKey && !trimmedKey.isEmpty }
    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Checks the key with Groq, keeps it, and moves on.
    func saveKey() async {
        let key = trimmedKey
        guard canSaveKey else { return }
        guard key.hasPrefix("gsk_"), key.count >= 20 else {
            apiKeyProblem = "Groq keys start with gsk_. Copy the whole key and paste it again."
            return
        }
        isCheckingKey = true
        let rejected = await Self.groqRejects(key)
        isCheckingKey = false
        // The user may have gone on, or changed the key, while Groq answered.
        guard step == .refinement, key == trimmedKey else { return }
        if rejected {
            apiKeyProblem = "Groq did not accept this key. Copy it again, or create a new one."
            return
        }
        guard appState.keychainManager?.saveAPIKey(key) == true else {
            apiKeyProblem = "macOS could not save the key in your Keychain. Try again."
            return
        }
        appState.refreshAPIKeyStatusFromStoredHint()
        apiKey = ""
        goForward()
    }

    /// True only when Groq says so. Without internet the key is kept: a
    /// dictation reports it if it turns out to be wrong.
    private static func groqRejects(_ key: String) async -> Bool {
        guard let url = URL(string: Constants.API.modelsEndpoint) else { return false }
        do {
            _ = try await GroqClient(apiKey: key).performRequest(URLRequest(url: url))
            return false
        } catch APIError.unauthorized {
            return true
        } catch {
            Log.ui.notice("Could not check the Groq key: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Permissions

    func allowMicrophone() {
        if permissions.microphoneDenied {
            // macOS asks only once; after that it has to be System Settings.
            permissions.openMicrophoneSettings()
            permissions.startPollingMicrophone(timeout: .infinity) { [weak self] _ in self?.comeForward() }
            return
        }
        Task {
            _ = await permissions.requestMicrophonePermission()
            permissions.checkMicrophonePermission()
        }
    }

    func chooseMicrophone(_ uid: String) {
        microphoneUID = uid
        settings.selectedInputDeviceUID = uid
        updateMeter()
    }

    private func updateMeter() {
        if step == .microphone, microphoneGranted {
            meter.start(deviceUID: microphoneUID)
        } else {
            meter.stop()
        }
    }

    func openAccessibilitySettings() {
        askedForAccessibility = true
        // Asking also puts Dictify in the list, or behind its "+" button, so
        // the user finds it there.
        permissions.openAccessibilitySettings(showSystemPrompt: true)
        permissions.startPollingAccessibility(timeout: .infinity) { _ in }
    }

    private func accessibilityChanged(_ granted: Bool) {
        let isNew = granted && !accessibilityGranted
        withMotionAnimation(.easeOut(duration: 0.35)) { accessibilityGranted = granted }
        // Back from System Settings, without having to look for the window.
        if isNew, askedForAccessibility, step == .accessibility { comeForward() }
    }

    private func comeForward() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.identifier == OnboardingWindow.identifier }?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Activation key

    /// The key's name as it is printed on the keyboard.
    var keyName: String {
        keyChoice == .middleClick ? "middle click" : settings.activationKey
    }

    func choose(_ choice: KeyChoice) {
        keyChoice = choice
        keyWorked = false
        if choice == .middleClick {
            settings.middleMouseEnabled = true
        } else {
            settings.middleMouseEnabled = middleClickWasOn
            settings.activationKey = choice.rawValue
        }
    }

    private func updateKeyTester() {
        isKeyDown = false
        if step == .key { keyTester.start() } else { keyTester.stop() }
    }

    // MARK: - First dictation

    /// The real trigger is live only here: on the other pages the key has
    /// nothing to type into.
    private func updateHotkey() {
        let wanted = step == .tryIt && canDictate
        guard wanted != hotkeyIsOn else { return }
        hotkeyIsOn = wanted
        setHotkey(wanted)
        // Turning it off ends a dictation that is being spoken.
        if !wanted, tryPhase == .listening {
            tryPhase = .idle
            dictationVoice = 0
        }
    }

    private func pipelineChanged(to state: PipelineState) {
        guard step == .tryIt else { return }
        switch state {
        case .recording:
            landingTask?.cancel()
            typed = ""
            reachedTranscription = false
            dictationVoiceLevel = VoiceLevel()
            tryPhase = .listening
            focusRequest += 1
        case .transcribing, .refining, .inserting:
            reachedTranscription = true
            tryPhase = .writing
        case .error(let message):
            tryPhase = .failed(message)
        case .idle:
            guard tryPhase == .listening || tryPhase == .writing else { return }
            guard reachedTranscription else {
                tryPhase = .idle
                return
            }
            waitForText()
        }
    }

    /// The key was let go too soon for a dictation. It comes from the key and
    /// not from the pipeline: a quick tap is over before a recording begins.
    func triggerWasTapped() {
        guard step == .tryIt, tryPhase != .writing else { return }
        tryPhase = .tooShort
    }

    /// The text can land a moment after the pipeline is done with it.
    private func waitForText() {
        landingTask?.cancel()
        landingTask = Task { [weak self] in
            for _ in 0..<20 {
                guard let self, !Task.isCancelled else { return }
                if !self.typed.isEmpty {
                    withMotionAnimation(.easeOut(duration: 0.35)) { self.tryPhase = .done }
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self, !Task.isCancelled else { return }
            self.tryPhase = .nothingHeard
        }
    }

    private func receiveDictationLevels(_ levels: [Float]) {
        guard step == .tryIt else { return }
        dictationVoice = tryPhase == .listening ? dictationVoiceLevel.update(levels) : 0
    }

    // MARK: - Last page

    func setOpensAtLogin(_ enabled: Bool) {
        opensAtLogin = LoginItem.set(enabled)
        settings.launchAtLogin = opensAtLogin
    }
}
