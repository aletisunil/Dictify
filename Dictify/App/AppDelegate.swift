import Cocoa
import Combine
import SwiftUI

// NSHostingView subclass that accepts the first mouse click even when its window
// is not the key window. This prevents the common macOS issue where clicking a
// button in a non-focused window only activates the window on the first click.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static private(set) weak var shared: AppDelegate?

    let appState = AppState()
    private var indicatorWindow: IndicatorWindow?
    private var keyMonitor: KeyMonitor?
    private var stickLink: StickLink?
    private var stickCapture: StickAudioCapture?
    /// Last value of the Experimental toggle we acted on, so a UserDefaults
    /// change for some unrelated key does not restart the link.
    private var stickEnabledApplied: Bool?
    private var pipeline: TranscriptionPipeline?
    private var permissionManager: PermissionManager?
    private var onboardingWindow: OnboardingWindow?
    private var onboardingFlow: OnboardingFlow?
    private var mainWindow: NSWindow?
    private var menuBarManager: MenuBarManager?
    private var mediaController: MediaPlaybackController?
    private(set) var updaterManager: UpdaterManager?
    private var cancellables = Set<AnyCancellable>()
    /// Set when the app was started by the system (login item, or a relaunch
    /// after restart) rather than by the user. Used to suppress the reopen
    /// event macOS can deliver right after such a launch.
    private var quietLaunchAt: Date?

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Info.plist declares a menu bar app (LSUIElement), so there is no Dock
        // icon until this asks for one. It has to be that way round: opening
        // the running app from Finder or Spotlight makes macOS restore the
        // declared type, which for a regular app brought the Dock icon back,
        // for good, with "Show App in Dock" off. Applied before AppKit finishes
        // launching, so that the icon is there from the start when it is on.
        applyDockVisibility(showInDock: appState.settings.showInDock, activate: false)
        appState.settings.keepExperimentalFeaturesInUse()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        Log.ui.notice("Dictify launched — v\(version, privacy: .public) (build \(build, privacy: .public)) on \(ProcessInfo.processInfo.operatingSystemVersionString, privacy: .public)")
        ensureAppSupportDirectory()
        applyAppearance(UserDefaults.standard.string(forKey: Constants.UI.appearancePreferenceKey) ?? AppearancePreference.system.rawValue)
        applyDockVisibility(showInDock: appState.settings.showInDock)

        permissionManager = PermissionManager()
        indicatorWindow = IndicatorWindow(appState: appState)
        let updaterManager = UpdaterManager()
        self.updaterManager = updaterManager

        let keychainManager = KeychainManager()
        let dictionaryStore = DictionaryStore()
        let snippetStore = SnippetStore()
        let historyStore = HistoryStore()
        let statsStore = StatsStore(historyStore: historyStore)

        appState.dictionaryStore = dictionaryStore
        appState.snippetStore = snippetStore
        appState.historyStore = historyStore
        appState.statsStore = statsStore
        appState.keychainManager = keychainManager

        let speechModels = SpeechModelManager()
        let trainingDataStore = TrainingDataStore()
        appState.speechModels = speechModels
        appState.trainingDataStore = trainingDataStore
        trainingDataStore.loadAll()
        let trainingRecorder = TrainingDataRecorder(root: trainingDataStore.root) { [weak trainingDataStore] id in
            Task { @MainActor in trainingDataStore?.reload(id) }
        }

        // Started here so the media helper is already reporting playback state
        // by the time the first hotkey lands, instead of the dictation paying
        // for a cold now-playing query.
        let mediaController = MediaPlaybackController(settings: appState.settings)
        self.mediaController = mediaController
        mediaController.start()

        pipeline = TranscriptionPipeline(
            appState: appState,
            keychainManager: keychainManager,
            dictionaryStore: dictionaryStore,
            snippetStore: snippetStore,
            historyStore: historyStore,
            statsStore: statsStore,
            mediaController: mediaController,
            parakeetEngine: speechModels.engine,
            trainingRecorder: trainingRecorder
        )

        menuBarManager = MenuBarManager(
            onOpen: { [weak self] in
                self?.openDictify()
            },
            checkForUpdatesItem: updaterManager.makeCheckForUpdatesMenuItem(),
            onQuit: {
                NSApp.terminate(nil)
            }
        )

        keyMonitor = KeyMonitor(
            onRecordingStart: { [weak self] trigger in
                // The trigger picks the microphone: the stick's button records
                // from the stick, `fn` and the mouse from this Mac.
                let source: AudioSourceChoice = trigger == .stick ? .stick : .microphone
                Task { await self?.pipeline?.startRecording(from: source) }
            },
            onRecordingStop: { [weak self] in
                Task { await self?.pipeline?.stopRecording() }
            },
            onRecordingCancel: { [weak self] in
                Task {
                    await self?.pipeline?.cancelRecording()
                    self?.onboardingFlow?.triggerWasTapped()
                }
            }
        )

        // The VoiceStick's button is a third trigger into the same recording
        // session as `fn`, and its microphone is a second capture source. The
        // device gates its own capture on the button, so audio frames arrive
        // whether or not we asked - the capture object keeps them either way.
        let stickLink = StickLink()
        let stickCapture = StickAudioCapture()
        if stickCapture == nil {
            Log.stick.error("no Opus decoder - the stick's button will record from this Mac's microphone")
        }
        stickLink.onButton = { [weak self] id, isDown in
            guard id == "primary" else { return }
            self?.keyMonitor?.setStickTrigger(pressed: isDown)
        }
        stickLink.onAudioFrame = { frame in
            stickCapture?.receive(frame)
        }
        stickLink.onStateChange = { [weak self] state in
            Log.stick.notice("link state: \(String(describing: state), privacy: .public)")
            guard let self else { return }
            self.appState.stickState = state
            self.appState.stickFirmware = stickLink.firmwareVersion
            if let caps = stickLink.audioCapabilities,
               let rate = caps.sampleRates.first, let frameMs = caps.frameMs.first {
                self.appState.stickAudioSummary =
                    "\(caps.codecs.first?.capitalized ?? "PCM"), \(rate / 1000) kHz mono, \(frameMs) ms frames"
            }
            // Hand the source over only while the link is usable, so a dictation
            // started after a disconnect falls back to the microphone.
            let source: AudioCaptureSource? = state.isReady ? stickCapture : nil
            Task { await self.pipeline?.setStickCapture(source) }
        }
        stickLink.onBatteryChange = { [weak self] battery in
            self?.appState.stickBatteryPercent = battery.percent
            self?.appState.stickCharging = battery.charging
        }
        self.stickLink = stickLink
        self.stickCapture = stickCapture

        // A login-item / restore launch is not a "default" launch. When the app
        // auto-starts at login we stay quietly in the menu bar instead of
        // throwing the main window in the user's face on every reboot.
        //
        // Only an explicit `true` counts as a user launch. The key is missing
        // on some system-initiated launches - notably the relaunch macOS does
        // after a restart when the app was running at shutdown - and treating a
        // missing key as a user launch is what made the window appear anyway.
        let defaultLaunchFlag = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool
        let isLoginLaunch = defaultLaunchFlag != true
        if isLoginLaunch { quietLaunchAt = Date() }
        Log.ui.notice("""
            Launch flow - defaultLaunchKey=\(defaultLaunchFlag.map(String.init(describing:)) ?? "absent", privacy: .public) \
            quietLaunch=\(isLoginLaunch, privacy: .public) \
            showInDock=\(self.appState.settings.showInDock, privacy: .public) \
            launchAtLogin=\(self.appState.settings.launchAtLogin, privacy: .public)
            """)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.syncStickEnabled() }
            }
            .store(in: &cancellables)

        decideLaunchFlow(isLoginLaunch: isLoginLaunch)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        permissionManager?.refreshAll()
        if appState.settings.hasCompletedOnboarding,
           permissionManager?.allPermissionsGranted == true,
           appState.permissionReGrantNeeded {
            appState.permissionReGrantNeeded = false
            _ = keyMonitor?.start()
        }
    }

    /// True if onboarding has finished. The stored flag is a plain UserDefaults
    /// bool, and a write can be lost if cfprefsd doesn't flush before a system
    /// shutdown — which made onboarding replay after a restart. Fall back to
    /// durable proof: a Groq API key in the Keychain or a downloaded speech
    /// model, both of which survive reboots. When the fallback fires, repair
    /// the flag so later launches trust it directly.
    ///
    /// Onboarding saves the key and starts the download early on, so neither
    /// proves anything while it is still on a page before the first dictation.
    @MainActor
    private func hasOnboardedDurably() -> Bool {
        if appState.settings.hasCompletedOnboarding { return true }
        if let step = appState.settings.onboardingStep, step < OnboardingFlow.Step.tryIt.rawValue { return false }
        let localModel = appState.settings.transcriptionProvider.parakeetModel
        let hasLocalModel = localModel.map { appState.speechModels?.isInstalled($0) == true } ?? false
        if hasLocalModel || appState.keychainManager?.hasAPIKey == true {
            appState.settings.hasCompletedOnboarding = true
            appState.settings.onboardingStep = nil
            return true
        }
        return false
    }

    @MainActor
    private func decideLaunchFlow(isLoginLaunch: Bool) {
        let completed = hasOnboardedDurably()
        let granted = permissionManager?.allPermissionsGranted == true

        if !completed {
            activateApp()
            showOnboarding()
            return
        }

        // Onboarding already done: background update checks can't interrupt
        // the first-run flow, safe to start now. First-run users start the
        // updater when onboarding completes instead.
        updaterManager?.start()

        if granted {
            startKeyMonitor()
            // Login launches stay in the menu bar; only user-initiated launches
            // surface the main window.
            if !isLoginLaunch { showMainWindow() }
            return
        }

        // Fully-onboarded user launched without permissions — could be a real
        // revocation, or just TCC still warming up after reboot. Poll briefly
        // before surfacing anything intrusive.
        waitForPermissionsOrSurfaceBanner(isLoginLaunch: isLoginLaunch)
    }

    @MainActor
    private func waitForPermissionsOrSurfaceBanner(isLoginLaunch: Bool) {
        guard let permissionManager else { return }

        let deadline = Date().addingTimeInterval(3.0)
        let checkInterval: TimeInterval = 0.5

        func poll() {
            permissionManager.checkAll()
            if permissionManager.allPermissionsGranted {
                appState.permissionReGrantNeeded = false
                startKeyMonitor()
                if !isLoginLaunch { showMainWindow() }
                return
            }
            if Date() >= deadline {
                appState.permissionReGrantNeeded = true
                if !isLoginLaunch { showMainWindow() }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + checkInterval) {
                MainActor.assumeIsolated { poll() }
            }
        }

        poll()
    }

    /// Forces the app-wide appearance. "system" follows macOS; "light"/"dark"
    /// pin the aqua/darkAqua appearance regardless of the system setting. The
    /// dynamic theme NSColors react automatically once NSApp.appearance changes.
    @MainActor
    func applyAppearance(_ preference: String) {
        NSApp.appearance = (AppearancePreference(rawValue: preference) ?? .system).nsAppearance
    }

    /// - Parameter activate: whether regaining the Dock icon should also pull
    ///   the app forward. True when the user flips the setting (the app is
    ///   already frontmost), false during launch, where activating would steal
    ///   focus from whatever the user is actually working in.
    @MainActor
    func applyDockVisibility(showInDock: Bool, activate: Bool = true) {
        let desired: NSApplication.ActivationPolicy = showInDock ? .regular : .accessory
        guard NSApp.activationPolicy() != desired else { return }
        NSApp.setActivationPolicy(desired)
        if showInDock && activate {
            NSApp.activate()
        }
    }

    /// Opens the window that is due: the setup until it is finished, and while
    /// it is being replayed; Dictify itself after that.
    @MainActor
    private func openDictify() {
        // The stored flag alone: `hasOnboardedDurably` repairs a lost one at
        // launch, and here would take a setup closed on a late page for done.
        if onboardingWindow == nil, appState.settings.hasCompletedOnboarding {
            showMainWindow()
        } else {
            showOnboarding()
        }
    }

    /// Someone who replays the setup is still set up: closing the window
    /// halfway goes back to a working Dictify (see `windowWillClose`).
    @MainActor
    func replayOnboarding() {
        keyMonitor?.stop()
        // Or the key would go live as soon as the permission is back, in the
        // middle of the setup. Closing the setup checks the permissions again.
        appState.permissionReGrantNeeded = false
        mainWindow?.orderOut(nil)
        releaseMainWindowContent()
        activateApp()
        showOnboarding()
    }

    @MainActor
    private func activateApp() {
        NSRunningApplication.current.activate()
    }

    /// Reliably brings a window to the foreground. `ignoringOtherApps: true`
    /// forces app activation even when another app is frontmost, and
    /// `orderFrontRegardless()` raises the window even before activation lands —
    /// needed because cooperative activation (and the `.accessory` policy) can
    /// otherwise leave the window opening behind the active app.
    @MainActor
    private func bringToFront(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Closing the main window must not quit — the global hotkey and
        // pipeline keep running in the background.
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // macOS can deliver a reopen right after relaunching the app itself at
        // login or after a restart. Honouring it would undo the quiet launch and
        // put the main window on screen, so ignore reopens that land in the
        // first moments of such a launch. A real Dock/Spotlight reopen by the
        // user comes later and still opens the window.
        if let quietLaunchAt, Date().timeIntervalSince(quietLaunchAt) < 3 {
            Log.ui.notice("Ignoring reopen \(Date().timeIntervalSince(quietLaunchAt), privacy: .public)s into a system-initiated launch")
            return true
        }
        if !flag {
            Task { @MainActor in openDictify() }
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Quitting mid-dictation must not leave system media paused forever.
        mediaController?.resumeOnTerminate()
        // Nor a browser's page accessibility tree on for good.
        PageAccessibility.shared.restoreAll()
        // Nor a parked dictation on the clipboard: nothing would be left to
        // put the user's own clipboard back. The transcription stays in
        // History either way.
        PasteboardStash.shared.restoreOnTerminate()
        appState.dictionaryStore?.flush()
        mediaController?.invalidate()
        keyMonitor?.invalidate()
        permissionManager?.invalidate()
        indicatorWindow?.invalidate()
        menuBarManager?.invalidate()
    }
    
    private func ensureAppSupportDirectory() {
        let dir = Constants.Storage.appSupportDirectory
        if !FileManager.default.fileExists(atPath: dir.path) {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                Log.storage.error("Failed to create Application Support dir: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Main Window

    @MainActor
    func showMainWindow(selectedTab: MainTab = .home, showMissingGroqAPIKeyWarning: Bool = false) {
        let rootView = MainWindowView(
            selection: selectedTab,
            showMissingGroqAPIKeyWarning: showMissingGroqAPIKeyWarning
        )
        .environmentObject(appState)

        if let window = mainWindow {
            window.contentView = NSHostingView(rootView: rootView)
            bringToFront(window)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Dictify"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .appWindowBackground
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 900, height: 620)
        window.center()
        window.contentView = NSHostingView(rootView: rootView)
        mainWindow = window
        bringToFront(window)
    }

    /// Lets go of the pages when the window is closed. A closed window keeps
    /// its views, and they go on being laid out and drawn for every change of
    /// `AppState`, unseen. The window itself stays, with its size and place;
    /// `showMainWindow` puts new pages in it.
    @MainActor
    private func releaseMainWindowContent() {
        // After the window is gone from the screen, or it would flash empty.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let window = self?.mainWindow, !window.isVisible, !window.isMiniaturized else { return }
                window.contentView = nil
            }
        }
    }

    /// Legacy alias — some call sites still ask to open "Settings".
    /// Routes to the main window on the matching tab.
    @MainActor
    func openSettings(selectedTab: SettingsTab? = nil, showMissingGroqAPIKeyWarning: Bool = false) {
        let mainTab: MainTab = {
            switch selectedTab {
            case .general: return .general
            case .api: return .api
            case .about: return .about
            case .snippets: return .snippets
            case .dictionary: return .dictionary
            case nil: return .general
            }
        }()
        showMainWindow(selectedTab: mainTab, showMissingGroqAPIKeyWarning: showMissingGroqAPIKeyWarning)
    }

    // MARK: - Onboarding

    @MainActor
    func showOnboarding() {
        guard let permissionManager, let speechModels = appState.speechModels else {
            Log.ui.error("showOnboarding called before launch finished")
            return
        }

        if let window = onboardingWindow {
            permissionManager.checkAll()
            bringToFront(window)
            return
        }

        permissionManager.checkAll()
        let flow = OnboardingFlow(
            appState: appState,
            models: speechModels,
            permissions: permissionManager,
            setHotkey: { [weak self] isOn in
                guard !isOn else { self?.startKeyMonitor(); return }
                self?.keyMonitor?.stop()
                // The key may still be held, and its release is not seen now.
                Task { await self?.pipeline?.cancelRecording() }
            },
            onFinish: { [weak self] in self?.completeOnboarding() }
        )
        let window = OnboardingWindow(contentView: FirstMouseHostingView(rootView: OnboardingView(flow: flow)))
        window.delegate = self
        onboardingFlow = flow
        onboardingWindow = window
        bringToFront(window)
    }

    /// Puts the main window behind the setup and melts the setup away.
    @MainActor
    private func completeOnboarding() {
        guard let window = onboardingWindow else { return }
        appState.permissionReGrantNeeded = false
        endOnboarding()

        let isFirstOpen = mainWindow == nil
        showMainWindow()
        // The same frame, so that nothing jumps when the setup uncovers it. Set
        // after the first layout, which adds the toolbar and its height.
        if isFirstOpen, let mainWindow {
            mainWindow.layoutIfNeeded()
            mainWindow.setFrame(window.frame, display: true)
        }
        window.orderFront(nil)
        window.meltAway { [weak self] in
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            self?.startKeyMonitor()
            self?.updaterManager?.start()
        }
    }

    /// Lets go of the setup: its microphone, key monitors and window reference.
    @MainActor
    private func endOnboarding() {
        onboardingFlow?.leave()
        onboardingFlow = nil
        onboardingWindow?.delegate = nil
        onboardingWindow = nil
    }

    /// Starts or stops the VoiceStick link to match the Experimental toggle.
    /// Safe to call repeatedly; it acts only when the setting actually changed.
    @MainActor
    private func syncStickEnabled() {
        guard permissionManager?.allPermissionsGranted == true else { return }
        let enabled = appState.settings.stickEnabled
        guard stickEnabledApplied != enabled else { return }
        // The first call applies the stored setting; later ones are the user
        // actually flipping the toggle. Only a flip is worth logging - the
        // feature is off by default, so logging the first application would
        // claim a change on every launch.
        let isFirstApplication = stickEnabledApplied == nil
        stickEnabledApplied = enabled

        if enabled {
            if !isFirstApplication { Log.stick.notice("link enabled in Experimental settings") }
            stickLink?.start()
        } else {
            stickLink?.stop()
            appState.stickState = .stopped
            appState.stickBatteryPercent = nil
            Task { await pipeline?.setStickCapture(nil) }
            if !isFirstApplication { Log.stick.notice("link disabled in Experimental settings") }
        }
    }

    @MainActor
    private func startKeyMonitor() {
        guard permissionManager?.allPermissionsGranted == true else {
            if appState.settings.hasCompletedOnboarding {
                appState.permissionReGrantNeeded = true
                showMainWindow()
            } else {
                showOnboarding()
            }
            return
        }

        guard keyMonitor?.start() == true else {
            keyMonitor?.stop()
            permissionManager?.checkAll()
            if appState.settings.hasCompletedOnboarding {
                appState.permissionReGrantNeeded = true
                showMainWindow()
            } else {
                showOnboarding()
            }
            return
        }

        syncStickEnabled()

        // Permissions granted and the hotkey is live — front-load the CoreAudio
        // graph so the first dictation doesn't pay the engine cold start.
        Task { [weak self] in
            await self?.pipeline?.prewarm()
        }
        // Same for a local speech model: load the ones in use now, not on
        // the first dictation.
        appState.speechModels?.prepareForCurrentSettings()
    }
}

// MARK: - NSWindowDelegate

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === mainWindow {
            releaseMainWindowContent()
        } else if window === onboardingWindow {
            // The user closed the setup. It continues on the same page next
            // time. If it was a replay, Dictify goes back to work.
            endOnboarding()
            if appState.settings.hasCompletedOnboarding { startKeyMonitor() }
        }
    }
}
