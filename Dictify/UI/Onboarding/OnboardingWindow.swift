import AppKit
import SwiftUI

/// The window of the first-run setup.
final class OnboardingWindow: NSWindow {
    static let identifier = NSUserInterfaceItemIdentifier("onboarding")

    init(contentView hostingView: NSView) {
        super.init(
            contentRect: NSRect(origin: .zero, size: OnboardingView.size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        identifier = Self.identifier
        title = "Set up Dictify"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        // Dynamic, like every colour inside: the window follows the system's
        // light or dark appearance, or the one chosen in Dictify's settings.
        backgroundColor = .appWindowBackground
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        // The reveal masks this container, whose layer is ours to change.
        let container = NSView(frame: NSRect(origin: .zero, size: OnboardingView.size))
        container.wantsLayer = true
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)
        contentView = container
        center()
    }

    /// Melts this window away from its "Start using Dictify" button outwards,
    /// which uncovers the window behind it. `completion` runs when it is gone.
    func meltAway(completion: @escaping @MainActor () -> Void) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = contentView?.layer else {
            // Not inside the button's own action, which closing the window ends.
            DispatchQueue.main.async { MainActor.assumeIsolated { completion() } }
            return
        }
        // The hole has to show the window behind, not this one's background.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }

        let bounds = layer.bounds
        // The button, in the layer's coordinates (y grows upwards).
        let center = CGPoint(x: 306, y: layer.contentsAreFlipped() ? 588 : bounds.height - 588)
        let frames = Self.meltFrames(in: bounds, from: center)
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.fillRule = .evenOdd
        mask.path = frames.last
        layer.mask = mask

        let animation = CAKeyframeAnimation(keyPath: "path")
        animation.values = frames
        animation.duration = 1.2
        animation.calculationMode = .linear
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion() } }
        mask.add(animation, forKey: "melt")
        CATransaction.commit()
    }

    /// The window minus a growing blob: a circle with round bumps that wobble
    /// along its edge. Every frame has the same number of points, so they blend.
    private static func meltFrames(in bounds: CGRect, from center: CGPoint) -> [CGPath] {
        let bumps = (0..<20).map { index in
            (angle: Double(index) / 20 * 2 * .pi, size: Double.random(in: 0.16...0.32), phase: Double.random(in: 0...(2 * .pi)))
        }
        // Far enough for the smallest radius to pass the farthest corner.
        let farthest = [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                        CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY)]
            .map { hypot($0.x - center.x, $0.y - center.y) }.max() ?? 0
        let frameCount = 48
        return (0...frameCount).map { frame in
            let t = Double(frame) / Double(frameCount)
            let radius = Double(farthest) * 1.05 * t * t * (3 - 2 * t)
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addLines(between: stride(from: 0.0, to: 360, by: 1.5).map { degrees in
                let angle = degrees / 180 * .pi
                // The outermost edge along this ray: the circle, or a bump
                // centred on it.
                let edge = bumps.reduce(radius) { edge, bump in
                    let size = radius * bump.size * (0.8 + 0.25 * sin(t * 7 + bump.phase))
                    let along = radius * cos(angle - bump.angle)
                    let across = radius * sin(angle - bump.angle)
                    guard along > 0, abs(across) < size else { return edge }
                    return max(edge, along + (size * size - across * across).squareRoot())
                }
                return CGPoint(x: center.x + edge * cos(angle), y: center.y + edge * sin(angle))
            })
            path.closeSubpath()
            return path
        }
    }
}
