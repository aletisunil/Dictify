import Foundation

// Training data for speech model fine-tuning. Each recording is a folder:
//
//   samples/<id>/
//     audio.wav               the audio as transcribed, 16 kHz mono 16-bit
//     recording.json          RecordingInfo: when, how long, audio format
//     transcripts/<model>.json  ProviderTranscriptRecord: one per model
//     refinement.json         RefinementRecord: what GPT-OSS got and returned
//     annotation.json         SampleAnnotation: the user's verified text
//
// Everything except annotation.json is written once and made read-only. The
// user's corrections live only in annotation.json, so the original audio and
// what each model heard can never be overwritten. AI-refined text is kept for
// reference but is never used as ground truth: refinement removes fillers,
// rephrases and expands snippets, so it is not what was said.

enum TrainingDataFormat {
    /// Bump when a file's meaning changes. Readers accept older versions.
    static let schemaVersion = 1
}

/// The recording itself. Immutable.
struct RecordingInfo: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var id: UUID
    var recordedAt: Date
    var durationSeconds: Double
    var sampleRate: Int
    var channelCount: Int
    var bitsPerSample: Int
    var sampleCount: Int
    var audioFile: String
    /// SHA-256 of audio.wav, so a changed or damaged file can be detected.
    var audioSHA256: String
    var peakAmplitude: Float
    var rmsAmplitude: Float
    /// "microphone" or "voicestick".
    var inputSource: String
    /// The model that produced the inserted text.
    var primaryProvider: String
    var appVersion: String
}

/// What one model heard. Immutable: a model's raw output is never edited.
struct ProviderTranscriptRecord: Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable {
        /// Its text went on to refinement and insertion.
        case primary
        /// Run in the background by training mode. Never inserted.
        case background
    }

    var schemaVersion: Int
    var provider: String
    var role: Role
    var modelName: String
    var modelVersion: String
    /// The model's output before any AI processing. Nil when it failed.
    var text: String?
    /// Why the model produced no text. "No speech detected" for silence.
    var error: String?
    var latencyMs: Int
    var modelLoadMs: Int
    var confidence: Double?
    /// The dictionary hint sent with the audio. Whisper only.
    var prompt: String?
    var completedAt: Date

    var providerValue: TranscriptionProvider? { TranscriptionProvider(rawValue: provider) }
}

/// The refinement step: its inputs and output. Immutable.
struct RefinementRecord: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        /// GPT-OSS returned text and it was used.
        case refined
        /// GPT-OSS returned text, but the output guard threw it out as not
        /// a cleanup of the transcript. The transcript was used instead.
        case guardRejected
        /// The request failed; the transcript was used instead.
        case failed
        /// Short utterance with nothing to clean, so no request was made.
        case skippedShortUtterance
        /// Refinement is turned off in settings.
        case disabled
        /// Transcription failed or found no speech, so nothing was refined.
        case notReached
    }

    struct Message: Codable, Equatable, Sendable {
        var role: String
        var content: String
    }

    struct DictionaryTerm: Codable, Equatable, Sendable {
        var term: String
        var heardAs: [String]
    }

    struct SnippetUsed: Codable, Equatable, Sendable {
        var cue: String
        var body: String
    }

    var schemaVersion: Int
    var status: Status
    var modelName: String?
    /// Groq's `system_fingerprint` for the request, when it sent one.
    var modelVersion: String?
    var reasoningEffort: String?
    /// The exact messages sent: system prompt, examples, dictionary,
    /// snippets, app and field context, transcript.
    var instructions: [Message]
    var dictionary: [DictionaryTerm]
    var snippets: [SnippetUsed]
    /// The transcript refinement started from: the main model's text after
    /// learned misheard-word replacements.
    var input: String?
    /// What GPT-OSS returned, before snippet expansion. Kept for reference.
    var output: String?
    /// The text Dictify inserted.
    var finalText: String?
    /// How long refinement took.
    var latencyMs: Int?
    var error: String?
    /// From the end of the recording to the text being inserted: the delay
    /// the user felt. Includes the main transcription and refinement.
    var totalLatencyMs: Int?
}

/// The user's review of a recording. The only file that changes.
struct SampleAnnotation: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case unverified
        /// `verifiedText` is exactly what was said, checked by the user.
        case verified
    }

    var schemaVersion: Int = TrainingDataFormat.schemaVersion
    var status: Status = .unverified
    /// Ground truth: the words actually spoken, as the user confirmed them.
    var verifiedText: String?
    var verifiedAt: Date?
    var excluded = false
    var exclusionReason: String?
    var updatedAt: Date?
}

/// Everything known about one recording, read back from its folder.
struct TrainingSample: Identifiable, Equatable, Sendable {
    var id: UUID { info.id }
    let folder: URL
    let info: RecordingInfo
    let transcripts: [ProviderTranscriptRecord]
    let refinement: RefinementRecord?
    let annotation: SampleAnnotation
    let diskBytes: Int64

    var audioURL: URL { folder.appendingPathComponent(info.audioFile) }

    var primaryTranscript: ProviderTranscriptRecord? {
        transcripts.first { $0.role == .primary }
    }

    /// The text to start a review from: the main model's raw output, never
    /// the refined text.
    var suggestedGroundTruth: String {
        annotation.verifiedText
            ?? primaryTranscript?.text
            ?? transcripts.compactMap(\.text).first
            ?? ""
    }

    // MARK: Dataset eligibility

    static let minimumDuration: TimeInterval = 0.5
    /// Parakeet fine-tuning recipes cap clips around 20 to 30 seconds. Longer
    /// dictations need splitting first, so they are left out for now.
    static let maximumDuration: TimeInterval = 30
    static let silencePeak: Float = 0.001

    enum Eligibility: Equatable {
        case eligible
        case needsReview
        case excluded([String])
    }

    /// Reasons this recording cannot go into a training set, whatever the
    /// review says. Empty when there are none.
    var automaticExclusions: [String] {
        var reasons: [String] = []
        if info.peakAmplitude < Self.silencePeak { reasons.append("Silent audio") }
        if info.durationSeconds < Self.minimumDuration { reasons.append("Shorter than 0.5 s") }
        if info.durationSeconds > Self.maximumDuration { reasons.append("Longer than 30 s") }
        return reasons
    }

    var eligibility: Eligibility {
        var reasons = automaticExclusions
        if annotation.excluded {
            reasons.insert(annotation.exclusionReason.map { "Excluded: \($0)" } ?? "Excluded by you", at: 0)
        }
        if !reasons.isEmpty { return .excluded(reasons) }
        let verified = annotation.status == .verified
            && !(annotation.verifiedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return verified ? .eligible : .needsReview
    }
}
