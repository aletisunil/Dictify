import Foundation
import LocalASR

/// A speech recognition model Dictify can transcribe with. The raw value is
/// stored in settings and in training data, so it must never change.
enum TranscriptionProvider: String, CaseIterable, Codable, Identifiable, Sendable {
    case whisperLargeV3Turbo = "whisper-large-v3-turbo"
    case parakeetTDTV2 = "parakeet-tdt-0.6b-v2"
    case parakeetTDTV3 = "parakeet-tdt-0.6b-v3"

    static let `default`: TranscriptionProvider = .whisperLargeV3Turbo

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .whisperLargeV3Turbo: return "Whisper Large V3 Turbo"
        case .parakeetTDTV2: return "Parakeet TDT 0.6B V2"
        case .parakeetTDTV3: return "Parakeet TDT 0.6B V3"
        }
    }

    /// Short name for tight spaces such as history and training rows.
    var shortName: String {
        switch self {
        case .whisperLargeV3Turbo: return "Whisper"
        case .parakeetTDTV2: return "Parakeet V2"
        case .parakeetTDTV3: return "Parakeet V3"
        }
    }

    /// Column prefix in exported training data.
    var exportKey: String {
        switch self {
        case .whisperLargeV3Turbo: return "whisper"
        case .parakeetTDTV2: return "parakeet_v2"
        case .parakeetTDTV3: return "parakeet_v3"
        }
    }

    var isLocal: Bool { parakeetModel != nil }

    var locationLabel: String { isLocal ? "Local" : "Cloud" }

    var summary: String {
        switch self {
        case .whisperLargeV3Turbo:
            return "Runs on Groq. Uses your dictionary as a spelling hint. Needs the internet."
        case .parakeetTDTV2:
            return "Runs on this Mac. English only, the most accurate local model for English."
        case .parakeetTDTV3:
            return "Runs on this Mac. 25 European languages."
        }
    }

    var parakeetModel: ParakeetModel? {
        switch self {
        case .whisperLargeV3Turbo: return nil
        case .parakeetTDTV2: return .tdtV2
        case .parakeetTDTV3: return .tdtV3
        }
    }

    init?(parakeetModel: ParakeetModel) {
        switch parakeetModel {
        case .tdtV2: self = .parakeetTDTV2
        case .tdtV3: self = .parakeetTDTV3
        }
    }

    /// Where the model comes from, as recorded in training data.
    var modelName: String {
        switch self {
        case .whisperLargeV3Turbo: return Constants.API.whisperModel
        case .parakeetTDTV2, .parakeetTDTV3: return parakeetModel?.repository ?? rawValue
        }
    }

    /// The runtime that served the model, as recorded in training data. Groq
    /// does not report a Whisper revision, so the host is all there is.
    var modelVersion: String {
        switch self {
        case .whisperLargeV3Turbo: return "Groq API"
        case .parakeetTDTV2, .parakeetTDTV3: return "\(ParakeetEngine.runtimeVersion), CoreML"
        }
    }
}
