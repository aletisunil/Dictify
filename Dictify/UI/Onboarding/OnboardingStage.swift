import AppKit
import SwiftUI

/// What stands next to the line on the blue stage. Positions are those of the
/// 960 x 640 window, like the line's own.
struct OnboardingStage: View {
    @ObservedObject var flow: OnboardingFlow

    private static let left: CGFloat = 482
    private static let width: CGFloat = 426

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            content
            if showsDownload { download }
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var content: some View {
        switch flow.step {
        case .welcome, .microphone:
            EmptyView()
        case .engine:
            Text(flow.engine == .local ? "stays\nright here" : "goes to Groq")
                .font(.onboardingSerif(25))
                .multilineTextAlignment(.center)
                .frame(width: 200)
                .onboardingRise(delay: 0.55)
                .id(flow.engine == .local)
                .offset(x: 595, y: flow.engine == .local ? 316 : 366)
        case .refinement:
            Group {
                Text("um, let’s meet at four, no, five tomorrow and uh bring the notes")
                    .font(.onboardingSerif(21))
                    .lineSpacing(4)
                    .frame(width: 300, alignment: .leading)
                    .offset(x: Self.left, y: 108)
                Text("Let’s meet at five tomorrow, and bring the notes.")
                    .font(.onboardingSerif(30))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 320, alignment: .trailing)
                    .offset(x: Self.left + Self.width - 320, y: 424)
            }
            .onboardingRise(delay: 0.55)
        case .accessibility:
            Group {
                Text("Dictify")
                    .font(.onboardingSerif(30))
                    .frame(width: Self.width)
                    .offset(x: Self.left, y: 176)
                if !flow.accessibilityGranted {
                    Text(AccessibilityAccess.isAddedByUser
                        ? "Privacy & Security\n\(AccessibilityAccess.pageName)"
                        : "Look for this switch in\nPrivacy & Security, \(AccessibilityAccess.pageName)")
                        .font(.system(size: 14))
                        .lineSpacing(4)
                        .multilineTextAlignment(.center)
                        .frame(width: Self.width)
                        .offset(x: Self.left, y: 424)
                }
            }
            .onboardingRise(delay: 0.55)
        case .key:
            Text(flow.keyName)
                .font(.system(size: flow.keyName.count < 3 ? 52 : flow.keyName.count < 9 ? 34 : 25, weight: .medium))
                .frame(width: 230, height: 230)
                .offset(x: 580, y: 188 + (flow.isKeyDown ? 16 : 0))
                .animation(.easeOut(duration: 0.11), value: flow.isKeyDown)
                .accessibilityHidden(true)
            Text(flow.keyWorked ? "That works." : "Press it now to check that it works")
                .font(.system(size: 14))
                .frame(width: Self.width)
                .offset(x: Self.left, y: 474)
                .onboardingRise(delay: 0.55)
        case .tryIt:
            messageCard
                .onboardingRise(delay: 0.55)
        case .done:
            tips
                .onboardingRise(delay: 0.55)
        }
    }

    // MARK: - Try page

    /// A real text field: the dictation is typed into it by the same code that
    /// types into every other app.
    private var messageCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("To: Maya")
                .font(.system(size: 13))
                .foregroundStyle(OnboardingPalette.softText)
                .padding(.bottom, 12)
            Rectangle()
                .fill(OnboardingPalette.border)
                .frame(height: 1)
            OnboardingMessageField(text: $flow.typed, focusRequest: flow.focusRequest)
                .padding(.top, 14)
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 14)
        .frame(width: Self.width, height: 206)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(OnboardingPalette.card))
        .offset(x: Self.left, y: 282)
    }

    // MARK: - Last page

    private var tips: some View {
        VStack(alignment: .leading, spacing: 26) {
            Text("Things to try")
                .font(.system(size: 14, weight: .semibold))
            if flow.hasSavedKey {
                tip("“Three o’clock, actually four”", "Only four gets typed. Dictify follows you when you change your mind.")
            } else {
                tip("Answer a message out loud", "Click into any text box, hold \(flow.keyName), and talk.")
            }
            tip("Say “signoff”, get your signature", "Set it up once in Snippets. Any short cue can become longer text.")
            tip("Teach it a name", "Add names and jargon to your Dictionary so they come out right.")
        }
        .frame(width: 430, alignment: .leading)
        .offset(x: Self.left, y: 92)
    }

    private func tip(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.onboardingSerif(25))
            Text(detail)
                .font(.system(size: 14))
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Download

    private var showsDownload: Bool {
        guard flow.engine == .local else { return false }
        // Also without a download: macOS prepares a model again after a while,
        // and this page has to wait for it.
        if flow.step == .tryIt, !flow.canDictate { return true }
        return flow.startedDownload && flow.step.rawValue >= OnboardingFlow.Step.refinement.rawValue && flow.step != .done
    }

    private var download: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(downloadText)
                Spacer()
                switch flow.modelStatus {
                case .downloading(let fraction), .preparing(let fraction):
                    // At 1 only macOS is still busy, for a time nobody knows.
                    if fraction < 1 {
                        Text("\(Int(fraction * 100))%")
                            .monospacedDigit()
                    }
                case .failed:
                    Button("Try again") { flow.startDownload() }
                        .buttonStyle(.plain)
                        .fontWeight(.semibold)
                        .underline()
                default:
                    EmptyView()
                }
            }
            .font(.system(size: 13))
            .frame(height: 18)
            if case .failed(let message) = flow.modelStatus {
                Text(message)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .help(message)
            } else {
                downloadBar
            }
        }
        .frame(width: Self.width)
        .offset(x: Self.left, y: 577)
    }

    private var downloadBar: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(.white.opacity(0.28))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white).frame(width: proxy.size.width * downloadFraction)
                }
        }
        .frame(height: 3)
        .opacity(flow.modelStatus == .ready ? 0 : 1)
        .accessibilityHidden(true)
    }

    private var downloadText: String {
        switch flow.modelStatus {
        case .notStarted, .downloading: return "Downloading your speech model"
        case .preparing: return "Getting it ready for this Mac"
        case .ready: return "Speech model ready"
        case .failed: return "The speech model is not ready."
        }
    }

    private var downloadFraction: CGFloat {
        switch flow.modelStatus {
        case .downloading(let fraction), .preparing(let fraction): return CGFloat(fraction)
        case .ready: return 1
        case .notStarted, .failed: return 0
        }
    }
}

/// The message field of the try page. An `NSTextView`, so that it is the same
/// kind of field the user will dictate into elsewhere.
private struct OnboardingMessageField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.font = .systemFont(ofSize: 18)
        textView.textColor = NSColor(OnboardingPalette.text)
        textView.insertionPointColor = OnboardingPalette.ink
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.setAccessibilityLabel("Message")
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        if textView.string != text { textView.string = text }
        guard context.coordinator.focusRequest != focusRequest else { return }
        context.coordinator.focusRequest = focusRequest
        // The view is not in the window yet when the page first appears.
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var focusRequest: Int?
        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }
    }
}
