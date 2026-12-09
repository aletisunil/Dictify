import CryptoKit
import Foundation

/// File layout and file access shared by the recorder and the store.
enum TrainingDataFiles {
    static let recordingFile = "recording.json"
    static let audioFile = "audio.wav"
    static let transcriptsFolder = "transcripts"
    static let refinementFile = "refinement.json"
    static let annotationFile = "annotation.json"

    static func samplesDirectory(in root: URL) -> URL {
        root.appendingPathComponent("samples", isDirectory: true)
    }

    static func folder(for id: UUID, in root: URL) -> URL {
        samplesDirectory(in: root).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    enum WriteError: LocalizedError {
        case alreadyExists(String)

        var errorDescription: String? {
            switch self {
            case .alreadyExists(let name): return "\(name) already exists and is never overwritten."
            }
        }
    }

    /// Writes a file that must never change: fails if it exists, then makes
    /// it read-only. The folder stays writable, so the sample can be deleted.
    static func writeImmutable(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            throw WriteError.alreadyExists(url.lastPathComponent)
        }
        try data.write(to: url, options: [.withoutOverwriting])
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Writes training data as a dictation goes through the pipeline. Each file
/// is independent, so the pipeline never waits on a write and the
/// background transcription can finish before or after the main one.
actor TrainingDataRecorder {
    nonisolated let root: URL
    private let onChange: @Sendable (UUID) -> Void

    init(root: URL = Constants.Storage.trainingDataDirectory, onChange: @escaping @Sendable (UUID) -> Void) {
        self.root = root
        self.onChange = onChange
    }

    func saveRecording(
        id: UUID,
        audio: CapturedAudio,
        recordedAt: Date,
        peak: Float,
        rms: Float,
        inputSource: String,
        primaryProvider: TranscriptionProvider
    ) {
        let folder = TrainingDataFiles.folder(for: id, in: root)
        let info = RecordingInfo(
            schemaVersion: TrainingDataFormat.schemaVersion,
            id: id,
            recordedAt: recordedAt,
            durationSeconds: audio.duration,
            sampleRate: Int(Constants.Audio.sampleRate),
            channelCount: Int(Constants.Audio.channels),
            bitsPerSample: 16,
            sampleCount: audio.samples.count,
            audioFile: TrainingDataFiles.audioFile,
            audioSHA256: TrainingDataFiles.sha256(audio.wav),
            peakAmplitude: peak,
            rmsAmplitude: rms,
            inputSource: inputSource,
            primaryProvider: primaryProvider.rawValue,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        )
        do {
            // Audio first: a recording.json always has its audio beside it.
            try TrainingDataFiles.writeImmutable(audio.wav, to: folder.appendingPathComponent(TrainingDataFiles.audioFile))
            try TrainingDataFiles.writeImmutable(
                TrainingDataFiles.encoder.encode(info),
                to: folder.appendingPathComponent(TrainingDataFiles.recordingFile)
            )
            Log.storage.notice("Training sample saved: \(id.uuidString, privacy: .public), \(audio.duration, privacy: .public)s")
        } catch {
            Log.storage.error("Training sample audio not saved: \(error.localizedDescription, privacy: .public)")
        }
        onChange(id)
    }

    func saveTranscript(id: UUID, _ record: ProviderTranscriptRecord) {
        let url = TrainingDataFiles.folder(for: id, in: root)
            .appendingPathComponent(TrainingDataFiles.transcriptsFolder, isDirectory: true)
            .appendingPathComponent("\(record.provider).json")
        do {
            try TrainingDataFiles.writeImmutable(TrainingDataFiles.encoder.encode(record), to: url)
        } catch {
            Log.storage.error("Training transcript not saved (\(record.provider, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
        onChange(id)
    }

    func saveRefinement(id: UUID, _ record: RefinementRecord) {
        let url = TrainingDataFiles.folder(for: id, in: root).appendingPathComponent(TrainingDataFiles.refinementFile)
        do {
            try TrainingDataFiles.writeImmutable(TrainingDataFiles.encoder.encode(record), to: url)
        } catch {
            Log.storage.error("Training refinement not saved: \(error.localizedDescription, privacy: .public)")
        }
        onChange(id)
    }
}
