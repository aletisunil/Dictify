import Foundation

struct TranscriptionRecord: Codable, Identifiable {
    var id: UUID
    var rawText: String
    var refinedText: String
    var date: Date
    var durationSeconds: Double
    /// True once the user has corrected this transcription in the History view.
    var edited: Bool
    /// The model that produced `rawText`. Nil for records made before
    /// providers could be chosen, which were all Whisper.
    var provider: String?

    init(id: UUID = UUID(), rawText: String, refinedText: String, durationSeconds: Double,
         provider: TranscriptionProvider? = nil) {
        self.id = id
        self.rawText = rawText
        self.refinedText = refinedText
        self.date = Date()
        self.durationSeconds = durationSeconds
        self.edited = false
        self.provider = provider?.rawValue
    }

    var providerValue: TranscriptionProvider? {
        provider.flatMap(TranscriptionProvider.init(rawValue:))
    }

    // Resilient decoding so that history written by an older app version (which
    // may be missing newer fields) always loads instead of being quarantined.
    // This is what keeps your history intact across upgrades.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        rawText = try c.decodeIfPresent(String.self, forKey: .rawText) ?? ""
        refinedText = try c.decodeIfPresent(String.self, forKey: .refinedText) ?? ""
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        edited = try c.decodeIfPresent(Bool.self, forKey: .edited) ?? false
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
    }
}
