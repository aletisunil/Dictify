import Foundation

/// Reads the training data back for review, and keeps the user's review in
/// each sample's annotation.json. The recorded files are never changed here.
@MainActor
final class TrainingDataStore: ObservableObject {
    /// Newest first. Folders without a complete recording are left out.
    @Published private(set) var samples: [TrainingSample] = []
    @Published private(set) var hasLoaded = false
    @Published private(set) var lastError: String?

    nonisolated let root: URL

    init(root: URL = Constants.Storage.trainingDataDirectory) {
        self.root = root
    }

    var samplesDirectory: URL { TrainingDataFiles.samplesDirectory(in: root) }

    var totalBytes: Int64 { samples.reduce(0) { $0 + $1.diskBytes } }
    var verifiedCount: Int { samples.filter { $0.annotation.status == .verified }.count }
    var eligibleCount: Int { samples.filter { $0.eligibility == .eligible }.count }
    var eligibleDuration: TimeInterval {
        samples.filter { $0.eligibility == .eligible }.reduce(0) { $0 + $1.info.durationSeconds }
    }

    func loadAll() {
        let root = root
        Task {
            let loaded = await Task.detached(priority: .utility) { Self.readAll(root: root) }.value
            samples = loaded
            hasLoaded = true
        }
    }

    /// Re-reads one sample after the recorder wrote to it.
    func reload(_ id: UUID) {
        let root = root
        Task {
            let sample = await Task.detached(priority: .utility) {
                Self.readSample(folder: TrainingDataFiles.folder(for: id, in: root))
            }.value
            guard let sample else { return }
            if let index = samples.firstIndex(where: { $0.id == id }) {
                samples[index] = sample
            } else {
                samples.insert(sample, at: 0)
                samples.sort { $0.info.recordedAt > $1.info.recordedAt }
            }
        }
    }

    // MARK: - Review

    /// Records `text` as exactly what was said.
    func verify(_ id: UUID, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateAnnotation(id) {
            $0.status = .verified
            $0.verifiedText = trimmed
            $0.verifiedAt = Date()
        }
    }

    /// Withdraws a verification. The text stays as a draft.
    func unverify(_ id: UUID) {
        updateAnnotation(id) {
            $0.status = .unverified
            $0.verifiedAt = nil
        }
    }

    func exclude(_ id: UUID, reason: String?) {
        let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        updateAnnotation(id) {
            $0.excluded = true
            $0.exclusionReason = (reason?.isEmpty ?? true) ? nil : reason
        }
    }

    func include(_ id: UUID) {
        updateAnnotation(id) {
            $0.excluded = false
            $0.exclusionReason = nil
        }
    }

    private func updateAnnotation(_ id: UUID, _ change: (inout SampleAnnotation) -> Void) {
        guard let index = samples.firstIndex(where: { $0.id == id }) else { return }
        let sample = samples[index]
        var annotation = sample.annotation
        change(&annotation)
        annotation.updatedAt = Date()
        do {
            let data = try TrainingDataFiles.encoder.encode(annotation)
            try data.write(to: sample.folder.appendingPathComponent(TrainingDataFiles.annotationFile), options: .atomic)
            samples[index] = TrainingSample(
                folder: sample.folder,
                info: sample.info,
                transcripts: sample.transcripts,
                refinement: sample.refinement,
                annotation: annotation,
                diskBytes: sample.diskBytes
            )
            lastError = nil
        } catch {
            Log.storage.error("Annotation not saved: \(error.localizedDescription, privacy: .public)")
            lastError = "Your review could not be saved: \(error.localizedDescription)"
        }
    }

    // MARK: - Deletion

    func delete(_ id: UUID) {
        guard let sample = samples.first(where: { $0.id == id }) else { return }
        do {
            try FileManager.default.removeItem(at: sample.folder)
            samples.removeAll { $0.id == id }
            Log.storage.notice("Training sample deleted: \(id.uuidString, privacy: .public)")
        } catch {
            lastError = "The recording could not be deleted: \(error.localizedDescription)"
        }
    }

    func deleteAll() {
        do {
            if FileManager.default.fileExists(atPath: samplesDirectory.path) {
                try FileManager.default.removeItem(at: samplesDirectory)
            }
            samples = []
            Log.storage.notice("All training samples deleted")
        } catch {
            lastError = "The training data could not be deleted: \(error.localizedDescription)"
            loadAll()
        }
    }

    // MARK: - Export

    struct ExportResult {
        var folder: URL
        /// Recordings in samples.csv and samples.jsonl: all of them.
        var sampleCount: Int
        /// Verified recordings in train_manifest.jsonl.
        var trainingCount: Int
    }

    /// Writes every recording to a new folder inside `parent`:
    ///
    ///     audio/<recorded at>_<id>.wav   16 kHz mono 16-bit, as recorded
    ///     samples.csv                    one row per recording, for Numbers or Excel
    ///     samples.jsonl                  the same, one JSON object per line
    ///     train_manifest.jsonl           NeMo manifest of the verified recordings
    ///
    /// Each row holds what every model heard and how long it took, the
    /// refined text, the total time to insertion and the verified text.
    func export(into parent: URL) throws -> ExportResult {
        let stamp = Self.fileStamp(Date())
        let folder = parent.appendingPathComponent("Dictify training data \(stamp)", isDirectory: true)
        let audioFolder = folder.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioFolder, withIntermediateDirectories: true)

        let providers = TranscriptionProvider.allCases
        var header = ["audio_file", "recorded_at", "duration_s", "main_model"]
        for provider in providers {
            header += ["\(provider.exportKey)_text", "\(provider.exportKey)_ms"]
        }
        header += ["refined_text", "refinement_model", "refinement_ms", "total_ms",
                   "verified_text", "status", "errors"]

        var csvRows = [header]
        var jsonLines: [String] = []
        var manifestLines: [String] = []
        let iso = ISO8601DateFormatter()

        for sample in samples.reversed() {
            let name = "\(Self.fileStamp(sample.info.recordedAt))_\(sample.id.uuidString.prefix(8)).wav"
            try FileManager.default.copyItem(at: sample.audioURL, to: audioFolder.appendingPathComponent(name))
            let audioPath = "audio/\(name)"
            let duration = (sample.info.durationSeconds * 100).rounded() / 100
            let byProvider = Dictionary(sample.transcripts.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
            let refinement = sample.refinement
            let refined = refinement?.status == .refined ? refinement?.finalText : nil
            var errors = sample.transcripts.compactMap { t in
                t.error.map { "\(t.providerValue?.shortName ?? t.provider): \($0)" }
            }
            if let error = refinement?.error { errors.append("Refinement: \(error)") }
            let status = Self.statusLabel(sample)

            var row = [audioPath, iso.string(from: sample.info.recordedAt), String(duration),
                       TranscriptionProvider(rawValue: sample.info.primaryProvider)?.shortName ?? sample.info.primaryProvider]
            var json: [String: Any] = [
                "audio_file": audioPath,
                "recorded_at": iso.string(from: sample.info.recordedAt),
                "duration_s": duration,
                "main_model": sample.info.primaryProvider,
                "status": status,
                "id": sample.id.uuidString,
            ]
            var models: [String: Any] = [:]
            for provider in providers {
                let transcript = byProvider[provider.rawValue]
                row += [transcript?.text ?? "", transcript.map { String($0.latencyMs) } ?? ""]
                if let transcript {
                    var entry: [String: Any] = ["model": transcript.modelName, "ms": transcript.latencyMs]
                    if let text = transcript.text { entry["text"] = text }
                    if let error = transcript.error { entry["error"] = error }
                    models[provider.rawValue] = entry
                }
            }
            json["transcripts"] = models
            row += [refined ?? "", refinement?.modelName ?? "",
                    refinement?.latencyMs.map(String.init) ?? "",
                    refinement?.totalLatencyMs.map(String.init) ?? "",
                    sample.annotation.verifiedText ?? "", status, errors.joined(separator: "; ")]
            if let refinement {
                var entry: [String: Any] = ["status": refinement.status.rawValue]
                if let refined { entry["text"] = refined }
                if let model = refinement.modelName { entry["model"] = model }
                if let ms = refinement.latencyMs { entry["ms"] = ms }
                json["refinement"] = entry
                if let total = refinement.totalLatencyMs { json["total_ms"] = total }
            }
            if let verified = sample.annotation.verifiedText { json["verified_text"] = verified }
            if !errors.isEmpty { json["errors"] = errors }
            csvRows.append(row)
            jsonLines.append(try Self.jsonLine(json))

            if sample.eligibility == .eligible, let verified = sample.annotation.verifiedText {
                manifestLines.append(try Self.jsonLine([
                    "audio_filepath": audioPath,
                    "duration": duration,
                    "text": verified,
                ]))
            }
        }

        // A byte order mark makes Excel read the file as UTF-8.
        let csv = "\u{FEFF}" + csvRows.map { $0.map(Self.csvField).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
        try Data(csv.utf8).write(to: folder.appendingPathComponent("samples.csv"), options: .atomic)
        try Data(Self.lines(jsonLines).utf8).write(to: folder.appendingPathComponent("samples.jsonl"), options: .atomic)
        try Data(Self.lines(manifestLines).utf8).write(to: folder.appendingPathComponent("train_manifest.jsonl"), options: .atomic)
        Log.storage.notice("Training data exported: \(jsonLines.count, privacy: .public) samples, \(manifestLines.count, privacy: .public) verified")
        return ExportResult(folder: folder, sampleCount: jsonLines.count, trainingCount: manifestLines.count)
    }

    private static func statusLabel(_ sample: TrainingSample) -> String {
        switch sample.eligibility {
        case .eligible: return "verified"
        case .needsReview: return "to review"
        case .excluded(let reasons): return "excluded: " + reasons.joined(separator: ", ")
        }
    }

    private static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: date)
    }

    private static func csvField(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func jsonLine(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func lines(_ lines: [String]) -> String {
        lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    // MARK: - Reading

    nonisolated static func readAll(root: URL) -> [TrainingSample] {
        let directory = TrainingDataFiles.samplesDirectory(in: root)
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        return folders.compactMap(readSample(folder:)).sorted { $0.info.recordedAt > $1.info.recordedAt }
    }

    nonisolated static func readSample(folder: URL) -> TrainingSample? {
        let decoder = TrainingDataFiles.decoder
        guard
            let data = try? Data(contentsOf: folder.appendingPathComponent(TrainingDataFiles.recordingFile)),
            let info = try? decoder.decode(RecordingInfo.self, from: data)
        else { return nil }

        let transcriptsFolder = folder.appendingPathComponent(TrainingDataFiles.transcriptsFolder, isDirectory: true)
        let transcriptFiles = (try? FileManager.default.contentsOfDirectory(at: transcriptsFolder, includingPropertiesForKeys: nil)) ?? []
        let transcripts = transcriptFiles
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(ProviderTranscriptRecord.self, from: Data(contentsOf: $0)) }
            .sorted { ($0.role == .primary ? 0 : 1, $0.provider) < ($1.role == .primary ? 0 : 1, $1.provider) }

        let refinement = (try? Data(contentsOf: folder.appendingPathComponent(TrainingDataFiles.refinementFile)))
            .flatMap { try? decoder.decode(RefinementRecord.self, from: $0) }
        let annotation = (try? Data(contentsOf: folder.appendingPathComponent(TrainingDataFiles.annotationFile)))
            .flatMap { try? decoder.decode(SampleAnnotation.self, from: $0) } ?? SampleAnnotation()

        return TrainingSample(
            folder: folder,
            info: info,
            transcripts: transcripts,
            refinement: refinement,
            annotation: annotation,
            diskBytes: folderSize(folder)
        )
    }

    nonisolated private static func folderSize(_ folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
