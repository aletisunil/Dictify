import SwiftUI

/// The left side: the question or the instruction, and the way on.
struct OnboardingColumn: View {
    @ObservedObject var flow: OnboardingFlow
    @ObservedObject var meter: MicrophoneMeter

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            page
                .frame(maxWidth: .infinity, alignment: .leading)
                .onboardingRise()
                .id(flow.step)
                .transition(.identity)
            Spacer(minLength: 0)
            footer
        }
        .padding(.top, 72)
        .padding(.horizontal, 44)
        .padding(.bottom, 32)
    }

    @ViewBuilder
    private var page: some View {
        switch flow.step {
        case .welcome: EmptyView()
        case .engine: enginePage
        case .refinement: refinementPage
        case .microphone: microphonePage
        case .accessibility: accessibilityPage
        case .key: keyPage
        case .tryIt: tryPage
        case .done: donePage
        }
    }

    // MARK: - Pages

    private var enginePage: some View {
        VStack(alignment: .leading, spacing: 22) {
            title("Where should your voice become text?")
            VStack(spacing: 10) {
                OnboardingOption(
                    title: "On this Mac",
                    detail: flow.isLocalSupported
                        ? "Your audio never leaves it. Works offline, no account. One download of about 500 MB."
                        : "Your audio never leaves it. Needs a Mac with Apple silicon.",
                    isSelected: flow.engine == .local
                ) { flow.engine = .local }
                    .disabled(!flow.isLocalSupported)
                    .opacity(flow.isLocalSupported ? 1 : 0.55)
                OnboardingOption(
                    title: "In the cloud",
                    detail: "Whisper, running on Groq. Nothing to download. Needs internet and a free API key.",
                    isSelected: flow.engine == .cloud
                ) { flow.engine = .cloud }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Speech model")
            if flow.isLocalSupported { note(languageNote) }
        }
    }

    private var languageNote: String {
        flow.localProvider == .parakeetTDTV2
            ? "This sets up English, the language of your Mac. 24 more European languages are in Settings. For anything else, choose the cloud."
            : "This covers English and 24 more European languages. For anything else, choose the cloud."
    }

    private var refinementPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            if flow.engine == .local {
                title("Want the ums taken out?")
                lead("AI can drop fillers, fix punctuation and follow you when you change your mind. This part is optional. It sends the text and a little of what surrounds your cursor to Groq, never your audio.")
            } else {
                title("Connect your Groq account")
                lead("One free key covers both jobs: turning speech into text, and tidying it up afterwards.")
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Groq API key")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityHidden(true)
                SecureField("Groq API key", text: $flow.apiKey, prompt: Text(flow.hasSavedKey ? "Saved in your Keychain" : "gsk_..."))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, design: .monospaced))
                    .padding(.horizontal, 13)
                    .frame(height: 42)
                    .background(fieldShape.fill(OnboardingPalette.card))
                    .overlay(fieldShape.strokeBorder(flow.apiKeyProblem == nil ? OnboardingPalette.border : OnboardingPalette.problem))
                    .disabled(flow.isCheckingKey)
                if let problem = flow.apiKeyProblem {
                    Text(problem)
                        .font(.system(size: 13))
                        .foregroundStyle(OnboardingPalette.problem)
                        .fixedSize(horizontal: false, vertical: true)
                }
                note(flow.hasSavedKey
                    ? "Paste another key to replace the one you have."
                    : "[Get a free key](https://console.groq.com/keys). It is kept in your Mac’s Keychain and sent only to Groq.")
            }
        }
    }

    @ViewBuilder
    private var microphonePage: some View {
        if flow.microphoneGranted {
            VStack(alignment: .leading, spacing: 18) {
                title("Say something.\nThat line is you.")
                lead("If it stays flat while you talk, choose another microphone.")
                OnboardingMicrophonePicker(selection: flow.microphoneUID) { flow.chooseMicrophone($0) }
                switch meter.problem {
                case .lidClosed:
                    warning("The MacBook microphone is off while the lid is closed. Open it, or connect another microphone.")
                case .unavailable:
                    warning("This microphone does not respond. Choose another one, or connect it again.")
                case nil:
                    EmptyView()
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 18) {
                title("Let Dictify hear you")
                lead(flow.microphoneDenied
                    ? "The microphone is off for Dictify. Turn it on in System Settings, under Privacy & Security, Microphone."
                    : "It listens only while you hold your key. The moment you let go, the microphone is off.")
            }
        }
    }

    private var accessibilityPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            title(flow.accessibilityGranted ? "Now it can type for you" : "Let Dictify type for you")
            if flow.accessibilityGranted {
                lead("Dictify can notice your key and put words where your cursor is, in any app.")
            } else if AccessibilityAccess.isAddedByUser {
                lead("Dictify needs this to notice your key, read the text around your cursor and type there. macOS will warn you, because it is broad access.")
                if flow.accessibilityLimited {
                    note("Dictify is allowed in some apps only. In the list, click the info button next to it and turn on “Control Your Entire Mac and All Apps”.")
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        settingsStep(1, "Click + below the list and choose Dictify.")
                        settingsStep(2, "Choose “Override System Protections”. With “Choose Apps”, it works only in those apps.")
                        settingsStep(3, "Confirm what macOS lists. This window then comes back.")
                    }
                }
            } else {
                lead("Turn on Dictify under \(AccessibilityAccess.pageName). That is how it notices your key and puts words where your cursor is.")
                if flow.askedForAccessibility {
                    note("Waiting for the switch. This window comes back when it is on.")
                }
            }
        }
    }

    private func settingsStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)").monospacedDigit().fontWeight(.semibold)
            note(text)
        }
        .font(.system(size: 13))
        .accessibilityElement(children: .combine)
    }

    private var keyPage: some View {
        VStack(alignment: .leading, spacing: 22) {
            title("Pick the key you’ll hold to talk")
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    keyOption(.fn, "fn", "Bottom left corner")
                    keyOption(.control, "control", "On any keyboard")
                }
                GridRow {
                    keyOption(.option, "option", "Either side")
                    keyOption(.middleClick, "middle click", "The mouse wheel")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Activation key")
            note(keyNote)
        }
    }

    private func keyOption(_ choice: OnboardingFlow.KeyChoice, _ name: String, _ detail: String) -> some View {
        OnboardingOption(title: name, detail: detail, isSelected: flow.keyChoice == choice) { flow.choose(choice) }
    }

    private var keyNote: String {
        switch flow.keyChoice {
        case .fn where Self.globeKeyDoesNothing:
            return "Quick taps are ignored. Only holding the key starts a dictation."
        case .fn:
            return "If fn also opens the emoji picker, set “Press globe key to” to “Do Nothing” in [Keyboard settings](x-apple.systempreferences:com.apple.Keyboard-Settings.extension)."
        case .middleClick:
            return "Some apps use middle click to close tabs or to paste. Your activation key keeps working too."
        default:
            return "Shortcuts that use \(flow.keyName) keep working. Quick taps are ignored."
        }
    }

    /// What macOS does with a press of the globe key; 0 is "Do Nothing".
    private static var globeKeyDoesNothing: Bool {
        UserDefaults(suiteName: "com.apple.HIToolbox")?.object(forKey: "AppleFnUsageType") as? Int == 0
    }

    private var tryPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            title(flow.tryPhase == .done ? "You just dictated." : "Go on, try it")
            lead(tryLead)
            if flow.tryPhase != .done {
                Text("“Um, let’s meet at four, no, five tomorrow. And uh, bring the notes.”")
                    .font(.onboardingSerif(21))
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if flow.canDictate {
                HStack(spacing: 12) {
                    Text(flow.keyName)
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(minWidth: 48, minHeight: 40)
                        .background(fieldShape.fill(flow.tryPhase == .listening ? OnboardingPalette.selectedCard : OnboardingPalette.card))
                        .overlay(fieldShape.strokeBorder(
                            flow.tryPhase == .listening ? OnboardingPalette.selection : OnboardingPalette.border,
                            lineWidth: flow.tryPhase == .listening ? 2 : 1
                        ))
                    Text(tryStatus)
                        .font(.system(size: 13))
                        .foregroundStyle(OnboardingPalette.softText)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var tryLead: String {
        guard flow.canDictate else {
            if flow.engine == .cloud {
                return "The cloud needs your Groq key first. Go back to add it, or continue and add it later in Settings."
            }
            if case .failed = flow.modelStatus {
                return "The speech model is not ready yet. Try again, or continue and get it later in Settings."
            }
            return "This is what you will read out loud, as soon as the speech model is ready."
        }
        switch flow.tryPhase {
        case .tooShort:
            return "That was a quick tap. Keep holding while you talk, then let go."
        case .nothingHeard:
            return "Dictify did not hear any words. Hold \(flow.keyName) again and speak up a little."
        case .failed(let message):
            return "That did not work: \(message). Hold \(flow.keyName) to try again."
        case .done:
            if !flow.hasSavedKey {
                return "Word for word, as you said it. Add a Groq key in Settings any time to have it tidied up."
            }
            let text = flow.typed.lowercased()
            return text.contains("five") && !text.contains("four")
                ? "The ums are gone, and so is four o’clock."
                : "It works the same way in every app, wherever your cursor is."
        case .idle, .listening, .writing:
            return "Hold \(flow.keyName), read this out loud, then let go."
        }
    }

    private var tryStatus: String {
        switch flow.tryPhase {
        case .listening: return "Listening. Let go when you are done."
        case .writing: return "Writing"
        case .done: return "Hold to go again"
        default: return "Hold to talk"
        }
    }

    private var donePage: some View {
        VStack(alignment: .leading, spacing: 30) {
            VStack(alignment: .leading, spacing: -11) {
                Text("That’s it.")
                Text("Go talk.")
            }
            .font(.onboardingSerif(60))
            .tracking(-1.8)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Toggle("Open Dictify when I log in", isOn: Binding(get: { flow.opensAtLogin }, set: { flow.setOpensAtLogin($0) }))
                .toggleStyle(.switch)
                .tint(Color(nsColor: OnboardingPalette.blue))
                .font(.system(size: 14))
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            Button { flow.goBack() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(OnboardingPalette.softText)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            .padding(.leading, -12)

            progress
            Spacer(minLength: 0)
            secondaryButton
            primaryButton
        }
    }

    private static let barHeights: [CGFloat] = [10, 18, 26, 22, 15, 9]

    private var progress: some View {
        HStack(spacing: 4) {
            ForEach(Self.barHeights.indices, id: \.self) { index in
                Capsule()
                    .fill(index < flow.step.rawValue ? OnboardingPalette.selection : OnboardingPalette.border)
                    .frame(width: 4, height: Self.barHeights[index])
            }
        }
        .frame(height: 26)
        .accessibilityElement()
        .accessibilityLabel("Step \(min(flow.step.rawValue, Self.barHeights.count)) of \(Self.barHeights.count)")
    }

    @ViewBuilder
    private var secondaryButton: some View {
        if flow.step == .refinement, !flow.hasSavedKey {
            Button(flow.engine == .local ? "Not now" : "Add it later") { flow.goForward() }
                .buttonStyle(OnboardingQuietButtonStyle())
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch flow.step {
        case .welcome:
            EmptyView()
        case .engine:
            primary(flow.engine == .local && flow.modelStatus.needsDownload ? "Download and continue" : "Continue") { flow.confirmEngine() }
        case .refinement:
            if flow.hasSavedKey, flow.apiKey.isEmpty {
                primary("Continue") { flow.goForward() }
            } else {
                primary(flow.isCheckingKey ? "Checking" : "Save key") { Task { await flow.saveKey() } }
                    .disabled(!flow.canSaveKey)
            }
        case .microphone:
            if flow.microphoneGranted {
                primary("Continue") { flow.goForward() }
            } else {
                primary(flow.microphoneDenied ? "Open System Settings" : "Allow microphone") { flow.allowMicrophone() }
            }
        case .accessibility:
            if flow.accessibilityGranted {
                primary("Continue") { flow.goForward() }
            } else {
                primary("Open System Settings") { flow.openAccessibilitySettings() }
            }
        case .key, .tryIt:
            primary("Continue") { flow.goForward() }
        case .done:
            primary("Start using Dictify") { flow.finish() }
        }
    }

    private func primary(_ label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .buttonStyle(OnboardingPrimaryButtonStyle())
            .keyboardShortcut(.defaultAction)
    }

    // MARK: - Text

    private var fieldShape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(.onboardingSerif(36))
            .tracking(-0.7)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func lead(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14))
            .lineSpacing(4)
            .foregroundStyle(OnboardingPalette.softText)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Small print. May hold Markdown links.
    private func note(_ text: String) -> some View {
        Text(.init(text))
            .font(.system(size: 13))
            .lineSpacing(3)
            .foregroundStyle(OnboardingPalette.softText)
            .tint(Color(nsColor: OnboardingPalette.ink))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 13))
            .foregroundStyle(OnboardingPalette.problem)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension OnboardingFlow.ModelStatus {
    /// Whether going on starts a download.
    var needsDownload: Bool {
        switch self {
        case .notStarted, .failed: return true
        case .downloading, .preparing, .ready: return false
        }
    }
}

private struct OnboardingMicrophonePicker: View {
    let selection: String
    let choose: (String) -> Void

    var body: some View {
        Menu {
            // Read each time the menu opens, so it lists what is connected now.
            Button(systemDefaultName) { choose("") }
            Divider()
            ForEach(AudioDeviceManager.inputDevices()) { device in
                Button(device.name) { choose(device.uid) }
            }
        } label: {
            HStack {
                Text(selectedName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
            }
            .font(.system(size: 14))
            .foregroundStyle(OnboardingPalette.text)
            .padding(.horizontal, 13)
            .frame(height: 42)
            .background(shape.fill(OnboardingPalette.card))
            .overlay(shape.strokeBorder(OnboardingPalette.border))
            .contentShape(shape)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Microphone")
        .accessibilityValue(selectedName)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    private var systemDefaultName: String {
        AudioDeviceManager.defaultInputDeviceName().map { "System Default (\($0))" } ?? "System Default"
    }

    private var selectedName: String {
        AudioDeviceManager.inputDevices().first { !selection.isEmpty && $0.uid == selection }?.name ?? systemDefaultName
    }
}
