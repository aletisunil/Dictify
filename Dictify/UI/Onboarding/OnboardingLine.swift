import AppKit
import SwiftUI

/// The pictures the onboarding line can draw. One continuous line runs through
/// every page and changes shape from one picture to the next.
enum OnboardingShape: Equatable {
    /// A voice wave that ends where the typed words begin (first page).
    case voiceIntoWords
    /// A voice wave above a text card (try page).
    case voiceOverCard
    /// A voice wave in the middle of the stage (microphone page).
    case voice
    case laptop
    case cloud
    case tangle
    case microphone
    case switchOff, switchOn
    case keyUp, keyDown
    /// A flat line near the bottom (last page).
    case rest

    var isVoice: Bool { self == .voice || self == .voiceOverCard || self == .voiceIntoWords }
    fileprivate var isKey: Bool { self == .keyUp || self == .keyDown }
}

/// Draws the onboarding line. `voice` (0...1) is how strongly a voice wave
/// swings: at 0 the line is flat, so it never suggests a sound nobody made.
struct OnboardingLine: NSViewRepresentable {
    let shape: OnboardingShape
    let voice: CGFloat
    let color: NSColor

    func makeNSView(context: Context) -> OnboardingLineView {
        let view = OnboardingLineView()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: OnboardingLineView, context: Context) {
        view.show(shape, voice: voice, color: color)
    }
}

final class OnboardingLineView: NSView {
    private let line = CAShapeLayer()
    private var link: CADisplayLink?

    private var shape: OnboardingShape?
    private var voice: CGFloat = 0
    private var color: NSColor = .white
    /// The swing on screen, which follows `voice` smoothly.
    private var amplitude: CGFloat = 0
    private var points: [CGPoint] = []
    private var morphFrom: [CGPoint] = []
    private var morphStart: CFTimeInterval = 0
    private var morphDuration: CFTimeInterval = 0
    private var lastFrame: CFTimeInterval = 0
    /// Set while the line draws itself in, once, when it first appears.
    private var introStart: CFTimeInterval?
    private static let introDuration: CFTimeInterval = 1.3

    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        line.fillColor = nil
        line.lineWidth = 5
        line.lineCap = .round
        line.lineJoin = .round
        line.actions = ["path": NSNull()]
        layer?.addSublayer(line)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // The shapes are written with y growing downwards.
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ newShape: OnboardingShape, voice newVoice: CGFloat, color newColor: NSColor) {
        voice = newVoice
        if newColor != color || line.strokeColor == nil {
            // The first colour is set at once; later ones fade with the page.
            let fades = line.strokeColor != nil && !reducesMotion
            color = newColor
            applyColor(over: fades ? 0.7 : 0)
        }
        if newShape != shape {
            let previous = shape
            shape = newShape
            morphFrom = points
            morphStart = CACurrentMediaTime()
            // A key press has to feel immediate.
            morphDuration = previous?.isKey == true && newShape.isKey ? 0.11 : 0.95
            if previous == nil { introStart = morphStart }
        }
        if reducesMotion { drawStill() } else { wake() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil, !reducesMotion else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// A layer keeps the colour it was given, so the light or dark version has
    /// to be picked again when the appearance changes.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor(over: 0)
    }

    private func applyColor(over duration: CFTimeInterval) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setDisableActions(duration == 0)
        effectiveAppearance.performAsCurrentDrawingAppearance { line.strokeColor = color.cgColor }
        CATransaction.commit()
    }

    private func wake() {
        guard link?.isPaused == true else { return }
        lastFrame = 0
        link?.isPaused = false
    }

    /// Reduce Motion: the picture without any movement. A voice wave still
    /// shows whether there is sound, in one fixed pose.
    private func drawStill() {
        guard let shape else { return }
        introStart = nil
        amplitude = voice > 0.05 ? 1 : 0
        points = OnboardingLineGeometry.points(for: shape, time: 0.9, amplitude: amplitude)
        draw(count: points.count)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let shape else { return }
        let now = CACurrentMediaTime()
        let elapsed = lastFrame == 0 ? 0 : min(now - lastFrame, 0.1)
        lastFrame = now
        amplitude += (voice - amplitude) * (1 - exp(-elapsed / 0.16))
        if voice == 0, amplitude < 0.004 { amplitude = 0 }

        var target = OnboardingLineGeometry.points(for: shape, time: now, amplitude: amplitude)
        let progress = morphFrom.count == target.count ? min((now - morphStart) / morphDuration, 1) : 1
        if progress < 1 {
            let eased = Self.easeInOut(progress)
            for index in target.indices {
                let from = morphFrom[index]
                target[index].x = from.x + (target[index].x - from.x) * eased
                target[index].y = from.y + (target[index].y - from.y) * eased
            }
        }
        points = target

        var count = points.count
        if let introStart {
            let part = min((now - introStart) / Self.introDuration, 1)
            count = max(2, Int(Double(count) * (1 - pow(1 - part, 3))))
            if part >= 1 { self.introStart = nil }
        }
        draw(count: count)

        // Nothing moves any more: stop until the next change, so a page left
        // open costs nothing.
        let swinging = shape.isVoice && (voice > 0 || amplitude > 0)
        if progress >= 1, introStart == nil, !swinging { link.isPaused = true }
    }

    private func draw(count: Int) {
        let path = CGMutablePath()
        path.addLines(between: Array(points.prefix(count)))
        line.path = path
    }

    private static func easeInOut(_ t: Double) -> CGFloat {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }
}

/// The shapes as lists of points, all of the same length, so any two can be
/// blended. Coordinates are those of the 960 x 640 window; the pictures after
/// the first page sit in the stage, right of the text column.
enum OnboardingLineGeometry {
    private static let count = 520
    private static let stageX: CGFloat = 430
    // Both ends run past what is visible, so the line never shows a tip.
    private static let left: CGFloat = 400
    private static let right: CGFloat = 990

    static func points(for shape: OnboardingShape, time: CFTimeInterval, amplitude: CGFloat) -> [CGPoint] {
        switch shape {
        case .voiceIntoWords: return wave(from: -20, to: 486, y: 404, height: 84, time: time, amplitude: amplitude)
        case .voiceOverCard: return wave(y: 176, height: 78, time: time, amplitude: amplitude)
        case .voice: return wave(y: 320, height: 120, time: time, amplitude: amplitude)
        case .rest: return wave(y: 520, height: 0, time: time, amplitude: 0)
        case .laptop: return laptop
        case .cloud: return cloud
        case .tangle: return tangle
        case .microphone: return microphone
        case .switchOff: return switchOff
        case .switchOn: return switchOn
        case .keyUp: return keyUp
        case .keyDown: return keyDown
        }
    }

    private static func wave(from start: CGFloat = left, to end: CGFloat = right, y: CGFloat, height: CGFloat, time: CFTimeInterval, amplitude: CGFloat) -> [CGPoint] {
        let beat = 0.62 + 0.38 * sin(time * 4.1) * sin(time * 1.7 + 1)
        return (0..<count).map { index in
            let u = CGFloat(index) / CGFloat(count - 1)
            let x = start + (end - start) * u
            guard height * amplitude > 0 else { return CGPoint(x: x, y: y) }
            let envelope = pow(sin(.pi * u), 2.2)
            let swing = sin(x * 0.085 + time * 5.2) * 0.62 + sin(x * 0.19 - time * 8.3) * 0.38
            return CGPoint(x: x, y: y + height * envelope * swing * beat * amplitude)
        }
    }

    private static let laptop = sampled { path in
        path.move(to: CGPoint(x: left, y: 442))
        path.addLine(to: point(123, 442))
        path.addLine(to: point(123, 266))
        path.addQuadCurve(to: point(141, 248), control: point(123, 248))
        path.addLine(to: point(389, 248))
        path.addQuadCurve(to: point(407, 266), control: point(407, 248))
        path.addLine(to: point(407, 442))
        path.addLine(to: point(442, 442))
        path.addQuadCurve(to: point(422, 462), control: point(442, 462))
        path.addLine(to: point(108, 462))
        path.addQuadCurve(to: point(88, 442), control: point(88, 462))
        path.addLine(to: CGPoint(x: right, y: 442))
    }

    private static let cloud = sampled { path in
        path.move(to: CGPoint(x: left, y: 440))
        path.addLine(to: point(155, 440))
        path.addCurve(to: point(148, 356), control1: point(98, 440), control2: point(90, 366))
        path.addCurve(to: point(250, 304), control1: point(142, 296), control2: point(210, 268))
        path.addCurve(to: point(376, 336), control1: point(278, 250), control2: point(372, 264))
        path.addCurve(to: point(378, 440), control1: point(442, 338), control2: point(442, 440))
        path.addLine(to: point(155, 440))
        path.addLine(to: CGPoint(x: right, y: 440))
    }

    private static let microphone = sampled { path in
        path.move(to: CGPoint(x: left, y: 480))
        path.addLine(to: point(265, 480))
        path.addLine(to: point(265, 436))
        path.addCurve(to: point(367, 336), control1: point(335, 436), control2: point(367, 390))
        path.addCurve(to: point(265, 436), control1: point(367, 390), control2: point(335, 436))
        path.addCurve(to: point(163, 336), control1: point(195, 436), control2: point(163, 390))
        path.addLine(to: point(210, 336))
        path.addLine(to: point(210, 226))
        path.addCurve(to: point(320, 226), control1: point(210, 154), control2: point(320, 154))
        path.addLine(to: point(320, 336))
        path.addCurve(to: point(210, 336), control1: point(320, 408), control2: point(210, 408))
        path.addLine(to: point(163, 336))
        path.addCurve(to: point(265, 436), control1: point(163, 390), control2: point(195, 436))
        path.addLine(to: point(265, 480))
        path.addLine(to: CGPoint(x: right, y: 480))
    }

    private static let switchOff = toggle(knobX: 205)
    private static let switchOn = toggle(knobX: 325)

    private static func toggle(knobX: CGFloat) -> [CGPoint] {
        sampled { path in
            path.move(to: CGPoint(x: left, y: 380))
            path.addLine(to: point(205, 380))
            path.addArc(center: point(205, 320), radius: 60, startAngle: .pi / 2, endAngle: .pi * 1.5, clockwise: false)
            path.addLine(to: point(325, 260))
            path.addArc(center: point(325, 320), radius: 60, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
            path.addLine(to: point(205, 380))
            path.addLine(to: point(knobX, 380))
            path.addLine(to: point(knobX, 362))
            path.addArc(center: point(knobX, 320), radius: 42, startAngle: .pi / 2, endAngle: .pi * 2.5, clockwise: false)
            path.addLine(to: point(knobX, 380))
            path.addLine(to: CGPoint(x: right, y: 380))
        }
    }

    private static let keyUp = keycap(drop: 0)
    private static let keyDown = keycap(drop: 16)

    /// A keycap seen slightly from above. `drop` is how far it is pressed.
    private static func keycap(drop d: CGFloat) -> [CGPoint] {
        sampled { path in
            path.move(to: CGPoint(x: left, y: 430))
            path.addLine(to: point(175, 430))
            path.addQuadCurve(to: point(150, 405), control: point(150, 430))
            path.addLine(to: point(150, 225 + d))
            path.addQuadCurve(to: point(175, 200 + d), control: point(150, 200 + d))
            path.addLine(to: point(355, 200 + d))
            path.addQuadCurve(to: point(380, 225 + d), control: point(380, 200 + d))
            path.addLine(to: point(380, 405))
            path.addQuadCurve(to: point(355, 430), control: point(380, 430))
            path.addLine(to: point(175, 430))
            path.addLine(to: point(192, 384 + d))
            path.addQuadCurve(to: point(176, 368 + d), control: point(176, 384 + d))
            path.addLine(to: point(176, 240 + d))
            path.addQuadCurve(to: point(194, 222 + d), control: point(176, 222 + d))
            path.addLine(to: point(336, 222 + d))
            path.addQuadCurve(to: point(354, 240 + d), control: point(354, 222 + d))
            path.addLine(to: point(354, 368 + d))
            path.addQuadCurve(to: point(338, 384 + d), control: point(354, 384 + d))
            path.addLine(to: point(192, 384 + d))
            path.addLine(to: point(175, 430))
            path.addLine(to: CGPoint(x: right, y: 430))
        }
    }

    /// Loops that come undone into a straight line: rambling speech, tidied.
    private static let tangle: [CGPoint] = (0..<count).map { index in
        let u = CGFloat(index) / CGFloat(count - 1)
        let k = min(u / 0.86, 1)
        let angle = -.pi * 2 * 10 * k
        let envelope = pow(max(0, sin(.pi * pow(k, 0.8))), 0.85)
        let radius = envelope * (58 + 20 * sin(k * 19) + 10 * sin(k * 43))
        let x = k < 1 ? left + 370 * k : left + 370 + 220 * (u - 0.86) / 0.14
        return CGPoint(
            x: x + radius * sin(angle),
            y: 318 + radius * (1 - cos(angle)) * 0.95 - radius * 0.95 + 14 * envelope * sin(k * 27)
        )
    }

    /// A point in the stage.
    private static func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: stageX + x, y: y) }

    /// Points spread evenly along the path that `build` draws.
    private static func sampled(_ build: (CGMutablePath) -> Void) -> [CGPoint] {
        let path = CGMutablePath()
        build(path)
        let outline = flattened(path)
        var lengths: [CGFloat] = [0]
        for (a, b) in zip(outline, outline.dropFirst()) {
            lengths.append(lengths[lengths.count - 1] + hypot(b.x - a.x, b.y - a.y))
        }
        let total = lengths[lengths.count - 1]
        var segment = 1
        return (0..<count).map { index in
            let distance = total * CGFloat(index) / CGFloat(count - 1)
            while segment < outline.count - 1, lengths[segment] < distance { segment += 1 }
            let a = outline[segment - 1], b = outline[segment]
            let span = lengths[segment] - lengths[segment - 1]
            let part = span > 0 ? (distance - lengths[segment - 1]) / span : 0
            return CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part)
        }
    }

    private static func flattened(_ path: CGPath) -> [CGPoint] {
        var outline: [CGPoint] = []
        let steps = 24
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let p = element.points
            switch element.type {
            case .moveToPoint, .addLineToPoint:
                outline.append(p[0])
            case .addQuadCurveToPoint:
                let start = outline[outline.count - 1]
                for step in 1...steps {
                    let t = CGFloat(step) / CGFloat(steps), s = 1 - t
                    outline.append(CGPoint(
                        x: s * s * start.x + 2 * s * t * p[0].x + t * t * p[1].x,
                        y: s * s * start.y + 2 * s * t * p[0].y + t * t * p[1].y
                    ))
                }
            case .addCurveToPoint:
                let start = outline[outline.count - 1]
                for step in 1...steps {
                    let t = CGFloat(step) / CGFloat(steps), s = 1 - t
                    let a = s * s * s, b = 3 * s * s * t, c = 3 * s * t * t, d = t * t * t
                    outline.append(CGPoint(
                        x: a * start.x + b * p[0].x + c * p[1].x + d * p[2].x,
                        y: a * start.y + b * p[0].y + c * p[1].y + d * p[2].y
                    ))
                }
            default:
                break
            }
        }
        return outline
    }
}
