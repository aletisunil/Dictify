import Combine
import Foundation

/// What the microphone hears and how long it has been on. Both change about
/// ten times a second during a recording, so they are not in `AppState`: every
/// page of the main window observes that, and would be drawn again each time.
/// Observe this only where the levels or the time are shown.
@MainActor
final class RecordingMeter: ObservableObject {
    private static let silence = [Float](repeating: 0, count: 15)

    @Published var levels = RecordingMeter.silence
    @Published var elapsed: TimeInterval = 0

    func reset() {
        levels = Self.silence
        elapsed = 0
    }
}
