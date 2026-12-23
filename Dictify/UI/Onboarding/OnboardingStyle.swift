import AppKit
import SwiftUI

/// Colours of the setup pages. The page itself is Dictify's own window colour,
/// cream or dark; these are the few the rest of the app has no name for. All of
/// them follow the appearance, also while the window is open.
enum OnboardingPalette {
    static let blue = NSColor(srgbRed: 0x24 / 255, green: 0x56 / 255, blue: 0xE6 / 255, alpha: 1)
    /// The line and links on the page: the blue is too dim on the dark one.
    static let ink = dynamic("onboardingInk", light: 0x2456E6, dark: 0x8FB0FF)
    static let text = Color(nsColor: dynamic("onboardingText", light: 0x22201B, dark: 0xF4F4F2))
    static let softText = Color(nsColor: dynamic("onboardingSoftText", light: 0x625C50, dark: 0xB4B4B1))
    static let card = Color(nsColor: dynamic("onboardingCard", light: 0xFBF4E5, dark: 0x292929))
    static let selectedCard = Color(nsColor: dynamic("onboardingSelectedCard", light: 0xFFFCF5, dark: 0x28324D))
    static let border = Color(nsColor: dynamic("onboardingBorder", light: 0xD8CFBC, dark: 0x414141))
    static let selection = Color(nsColor: dynamic("onboardingSelection", light: 0x3F6DF0, dark: 0x5C86FF))
    static let problem = Color(nsColor: dynamic("onboardingProblem", light: 0xA6362B, dark: 0xFF8B80))

    private static func dynamic(_ name: String, light: Int, dark: Int) -> NSColor {
        NSColor(name: name) { appearance in
            let hex = appearance.isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
                green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}

extension Font {
    /// New York, the system serif.
    static func onboardingSerif(_ size: CGFloat) -> Font { .system(size: size, design: .serif) }
}

struct OnboardingPrimaryButtonStyle: ButtonStyle {
    var isLarge = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: isLarge ? 16 : 14, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, isLarge ? 24 : 18)
            .frame(height: isLarge ? 48 : 40)
            .background(
                RoundedRectangle(cornerRadius: isLarge ? 12 : 10, style: .continuous)
                    .fill(Color(nsColor: OnboardingPalette.blue))
            )
            .brightness(configuration.isPressed ? -0.08 : 0)
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
    }
}

struct OnboardingQuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14))
            .foregroundStyle(OnboardingPalette.softText)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(height: 40)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

/// One option of a choice: a title, a line about it, and a clear selected state.
struct OnboardingOption: View {
    let title: String
    let detail: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(OnboardingPalette.text)
                Text(detail)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .foregroundStyle(OnboardingPalette.softText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 15)
            .padding(.vertical, 14)
            .background(shape.fill(isSelected ? OnboardingPalette.selectedCard : OnboardingPalette.card))
            .overlay(shape.strokeBorder(
                isSelected ? OnboardingPalette.selection : OnboardingPalette.border,
                lineWidth: isSelected ? 2 : 1
            ))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }
}

/// Fades a page's content in from slightly below. With Reduce Motion it is
/// simply there.
private struct OnboardingRise: ViewModifier {
    let delay: Double
    let blur: CGFloat
    @State private var isShown = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(isShown ? 1 : 0)
            .offset(y: isShown ? 0 : 14)
            .blur(radius: isShown ? 0 : blur)
            .onAppear {
                guard !isShown else { return }
                withAnimation(.timingCurve(0.2, 0.7, 0.2, 1, duration: blur > 0 ? 1 : 0.6).delay(delay)) { isShown = true }
            }
    }
}

extension View {
    func onboardingRise(delay: Double = 0.18, blur: CGFloat = 0) -> some View {
        modifier(OnboardingRise(delay: delay, blur: blur))
    }
}
