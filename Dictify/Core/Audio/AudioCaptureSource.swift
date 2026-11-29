import Foundation

/// Where a dictation's audio comes from.
///
/// `TranscriptionPipeline` drives capture through this, so the microphone and a
/// Bluetooth device look the same to it. Both deliver the same payload: raw
/// 32-bit float samples, mono, at `Constants.Audio.sampleRate`, which is what
/// `WAVEncoder.encode(pcmData:)` expects.
protocol AudioCaptureSource: AnyObject, Sendable {
    var isRecording: Bool { get }
    var recordingDuration: TimeInterval { get }

    /// Opens capture. `preferredDeviceUID` is meaningful only to the microphone
    /// source; a device with its own microphone ignores it.
    func startCapture(
        preferredDeviceUID: String,
        levelCallback: @escaping @MainActor @Sendable ([Float]) -> Void,
        onInterruption: @escaping @Sendable (AudioEngineInterruption) -> Void
    ) async throws

    /// Closes capture and hands over everything recorded. Discardable: the
    /// unwind paths call it only to release the device.
    @discardableResult
    func stopCapture() -> Data
}

extension AudioEngine: AudioCaptureSource {}

/// Which source a dictation should record from.
enum AudioSourceChoice: Equatable {
    case microphone
    case stick
}
