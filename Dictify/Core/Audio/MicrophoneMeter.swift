import Foundation

/// Turns the capture levels into one 0...1 value that is 0 unless someone
/// speaks. Measured against the room's own noise, so a fan does not move it
/// and a quiet microphone still does.
struct VoiceLevel {
    /// The room, in dBFS. Drops to a quieter moment at once and creeps up
    /// slowly, so speech does not become the new normal.
    private var floor: Float = -50
    private static let floorRange: ClosedRange<Float> = -60 ... -35
    private static let risePerUpdate: Float = 0.1
    /// How far above the room a sound starts to count, and is full strength.
    private static let gate: Float = 10
    private static let span: Float = 18

    /// `levels` are the bars from `AudioEngine`: RMS times 5, capped at 1.
    mutating func update(_ levels: [Float]) -> CGFloat {
        // The whole buffer, not its loudest part: a key click is loud for a few
        // milliseconds, a voice lasts.
        let power = levels.reduce(0) { $0 + $1 * $1 } / Float(max(levels.count, 1))
        let level = 20 * log10(max(power.squareRoot() / 5, 1e-6))
        floor = min(max(level < floor ? level : floor + Self.risePerUpdate, Self.floorRange.lowerBound), Self.floorRange.upperBound)
        return CGFloat(min(max((level - floor - Self.gate) / Self.span, 0), 1))
    }
}

/// Listens to the chosen microphone to show that it works. Nothing is recorded
/// or kept, and the microphone is released as soon as `stop` is called.
@MainActor
final class MicrophoneMeter: ObservableObject {
    enum Problem: Equatable {
        case lidClosed
        case unavailable
    }

    @Published private(set) var voice: CGFloat = 0
    @Published private(set) var problem: Problem?

    private let engine = AudioEngine(keepsAudio: false)
    /// The latest session, kept after `stop` until the next one has seen it end.
    private var session: Task<Void, Never>?
    private var isListening = false
    private var level = VoiceLevel()

    /// Starts listening, or starts again when the choice of microphone changed.
    func start(deviceUID: String) {
        let previous = session
        stop()
        isListening = true
        session = Task { [weak self] in
            // Both use the one engine: the last session has to be done with it,
            // or its clean-up would end this one.
            await previous?.value
            // A device that drops out (headset off, route change) is tried
            // again: the system may have moved to another one.
            while !Task.isCancelled {
                guard let self else { return }
                let (interruptions, interrupted) = AsyncStream.makeStream(of: Void.self)
                do {
                    try await self.engine.startCapture(
                        preferredDeviceUID: deviceUID,
                        levelCallback: { [weak self] levels in self?.receive(levels) },
                        onInterruption: { _ in interrupted.finish() }
                    )
                    self.problem = nil
                    for await _ in interruptions {}
                } catch {
                    guard !Task.isCancelled else { return }
                    if case AudioEngineError.builtInMicrophoneOffLidClosed = error {
                        self.problem = .lidClosed
                    } else {
                        self.problem = .unavailable
                    }
                }
                self.engine.stopCapture()
                guard !Task.isCancelled else { return }
                self.voice = 0
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Does nothing when it is not listening. Even stopping the engine touches
    /// the microphone, and macOS would ask for access before its page is up.
    func stop() {
        guard isListening else { return }
        isListening = false
        session?.cancel()
        engine.stopCapture()
        level = VoiceLevel()
        voice = 0
        problem = nil
    }

    private func receive(_ levels: [Float]) {
        // A buffer can still arrive after `stop`.
        guard isListening else { return }
        voice = level.update(levels)
    }
}
