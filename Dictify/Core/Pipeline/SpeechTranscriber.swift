import Foundation
import LocalASR

/// One recording, in both forms the providers take.
struct CapturedAudio: Sendable {
    /// 32-bit float samples, mono, at `Constants.Audio.sampleRate`.
    let samples: [Float]
    /// The same audio as a 16-bit PCM WAV file.
    let wav: Data

    init(pcmData: Data) {
        samples = pcmData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        wav = WAVEncoder.encode(pcmData: pcmData)
    }

    var duration: TimeInterval { Double(samples.count) / Constants.Audio.sampleRate }
}

/// What one provider heard.
struct ProviderTranscript: Sendable {
    let provider: TranscriptionProvider
    let text: String
    /// Wall time from request to result, model load included. For Whisper
    /// this includes the upload.
    let latency: TimeInterval
    /// Time spent loading a local model that was not in memory. Zero for the
    /// cloud and for a model that was loaded.
    let modelLoadTime: TimeInterval
    /// Mean token confidence of a local model, 0...1.
    let confidence: Double?
}

enum TranscriptionProviderError: LocalizedError {
    case modelNotDownloaded(TranscriptionProvider)
    case unsupportedHardware

    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded(let provider):
            return "\(provider.shortName) is not downloaded. Open Speech Models to download it."
        case .unsupportedHardware:
            return "Local models need a Mac with Apple silicon."
        }
    }
}

/// Sends a recording to the chosen provider. Stateless apart from the
/// services it holds, so the main and the training-mode transcriptions
/// share it.
final class SpeechTranscriber: Sendable {
    private let whisper: WhisperService
    private let engine: ParakeetEngine

    init(whisper: WhisperService, engine: ParakeetEngine) {
        self.whisper = whisper
        self.engine = engine
    }

    /// True when the provider can run now: Whisper always (the API key is
    /// checked when it is used), a local model once downloaded.
    func isAvailable(_ provider: TranscriptionProvider) -> Bool {
        provider.parakeetModel.map(engine.isInstalled) ?? true
    }

    /// Call as a recording starts; see `ParakeetEngine.warmUp`.
    func warmUp(_ provider: TranscriptionProvider) async {
        guard let model = provider.parakeetModel else { return }
        await engine.warmUp(model)
    }

    /// Throws `APIError.emptyTranscription` when nothing was said.
    func transcribe(
        _ audio: CapturedAudio,
        with provider: TranscriptionProvider,
        dictionaryPrompt: String
    ) async throws -> ProviderTranscript {
        let start = ContinuousClock.now
        switch provider.parakeetModel {
        case nil:
            let text = try await whisper.transcribe(wavData: audio.wav, dictionaryPrompt: dictionaryPrompt)
            return ProviderTranscript(
                provider: provider,
                text: text,
                latency: Self.seconds(since: start),
                modelLoadTime: 0,
                confidence: nil
            )
        case let model?:
            guard ParakeetEngine.isSupportedHardware else { throw TranscriptionProviderError.unsupportedHardware }
            guard engine.isInstalled(model) else { throw TranscriptionProviderError.modelNotDownloaded(provider) }
            let result: ParakeetTranscription
            do {
                result = try await engine.transcribe(audio.samples, with: model)
            } catch let error as ParakeetEngineError {
                if case .notInstalled = error { throw TranscriptionProviderError.modelNotDownloaded(provider) }
                throw error
            }
            try Task.checkCancellation()
            guard !result.text.isEmpty else { throw APIError.emptyTranscription }
            return ProviderTranscript(
                provider: provider,
                text: result.text,
                latency: Self.seconds(since: start),
                modelLoadTime: result.loadTime,
                confidence: Double(result.confidence)
            )
        }
    }

    static func seconds(since start: ContinuousClock.Instant) -> TimeInterval {
        let parts = (ContinuousClock.now - start).components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
