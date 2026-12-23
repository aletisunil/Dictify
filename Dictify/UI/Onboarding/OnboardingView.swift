import SwiftUI

/// The first-run setup. The first page is one sheet of Dictify's own paper; on
/// the next ones a blue stage slides in on the right, where the same line draws
/// what the text on the left is about.
struct OnboardingView: View {
    static let size = CGSize(width: 960, height: 640)
    nonisolated static let columnWidth: CGFloat = 430

    @ObservedObject var flow: OnboardingFlow
    @ObservedObject var meter: MicrophoneMeter
    @StateObject private var demo = OnboardingDemo()

    init(flow: OnboardingFlow) {
        self.flow = flow
        meter = flow.meter
    }

    private var isWelcome: Bool { flow.step == .welcome }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.appWindowBackground
            if !isWelcome {
                OnboardingColumn(flow: flow, meter: meter)
                    .frame(width: Self.columnWidth, height: Self.size.height)
            }
            stage
        }
        .foregroundStyle(OnboardingPalette.text)
        .frame(width: Self.size.width, height: Self.size.height)
        .ignoresSafeArea()
        .task(id: isWelcome) {
            if isWelcome { await demo.run() }
        }
    }

    private var stage: some View {
        ZStack(alignment: .topLeading) {
            ZStack {
                Color.appWindowBackground
                Color(nsColor: OnboardingPalette.blue).opacity(isWelcome ? 0 : 1)
            }
            .animation(motion(.easeInOut(duration: 0.7)), value: isWelcome)
            .allowsHitTesting(false)
            OnboardingLine(shape: shape, voice: voice, color: isWelcome ? OnboardingPalette.ink : .white)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            if isWelcome {
                OnboardingWelcome(demo: demo) { flow.goForward() }
            } else {
                OnboardingStage(flow: flow)
                    .id(flow.step)
                    .transition(.identity)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .mask(alignment: .trailing) {
            Rectangle()
                .frame(width: isWelcome ? Self.size.width : Self.size.width - Self.columnWidth)
                .animation(motion(.timingCurve(0.65, 0, 0.15, 1, duration: 0.95)), value: isWelcome)
        }
        // The mask only hides: without this the stage would take the clicks
        // meant for the column.
        .contentShape(StageArea(isFull: isWelcome))
    }

    private func motion(_ animation: Animation) -> Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : animation
    }

    private var shape: OnboardingShape {
        switch flow.step {
        case .welcome: return .voiceIntoWords
        case .engine: return flow.engine == .local ? .laptop : .cloud
        case .refinement: return .tangle
        case .microphone: return flow.microphoneGranted ? .voice : .microphone
        case .accessibility: return flow.accessibilityGranted ? .switchOn : .switchOff
        case .key: return flow.isKeyDown ? .keyDown : .keyUp
        case .tryIt: return .voiceOverCard
        case .done: return .rest
        }
    }

    private var voice: CGFloat {
        switch flow.step {
        case .welcome: return demo.isTalking ? 1 : 0
        case .microphone: return meter.voice
        case .tryIt: return flow.dictationVoice
        default: return 0
        }
    }

    private struct StageArea: Shape {
        let isFull: Bool
        func path(in rect: CGRect) -> Path {
            Path(isFull ? rect : rect.divided(atDistance: OnboardingView.columnWidth, from: .minXEdge).remainder)
        }
    }
}

// MARK: - First page

/// Plays a few sentences on the first page: the line swings while someone would
/// be talking, and the words come out where it ends. It stops after the last.
@MainActor
final class OnboardingDemo: ObservableObject {
    @Published private(set) var text = ""
    @Published private(set) var isTalking = false

    private static let sentences = [
        "Running late, start without me.",
        "Let’s meet at five, not four.",
        "Thanks, this looks great.",
    ]

    func run() async {
        isTalking = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            text = Self.sentences[0]
            isTalking = true
            return
        }
        do {
            text = ""
            try await Task.sleep(for: .seconds(1.5))
            for (index, sentence) in Self.sentences.enumerated() {
                if index > 0 { try await Task.sleep(for: .seconds(3.1)) }
                text = ""
                isTalking = true
                try await Task.sleep(for: .seconds(0.45))
                for count in 1...sentence.count {
                    text = String(sentence.prefix(count))
                    // The voice stops a little before the last words are out.
                    if count == sentence.count - 3 { isTalking = false }
                    try await Task.sleep(for: .seconds(1.65 / Double(sentence.count)))
                }
            }
        } catch {
            isTalking = false
        }
    }
}

private struct OnboardingWelcome: View {
    @ObservedObject var demo: OnboardingDemo
    let start: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: -25) {
                Text("You talk.")
                Text("It types.")
            }
            .font(.onboardingSerif(104))
            .tracking(-3.6)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .onboardingRise(delay: 0.5, blur: 14)
            .offset(x: 56, y: 72)

            HStack(spacing: 4) {
                Text(demo.text)
                    .font(.onboardingSerif(29))
                    .fixedSize()
                Rectangle()
                    .fill(Color(nsColor: OnboardingPalette.ink))
                    .frame(width: 2, height: 30)
            }
            .frame(height: 52)
            .offset(x: 498, y: 378)
            .accessibilityHidden(true)

            HStack(alignment: .bottom) {
                Text("Hold a key, say what you mean, and it lands wherever your cursor is.")
                    .font(.system(size: 17))
                    .lineSpacing(4)
                    .frame(width: 400, alignment: .leading)
                Spacer()
                Button("Set up Dictify", action: start)
                    .buttonStyle(OnboardingPrimaryButtonStyle(isLarge: true))
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 56)
            .padding(.bottom, 44)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .onboardingRise(delay: 1.3, blur: 14)
        }
    }
}
