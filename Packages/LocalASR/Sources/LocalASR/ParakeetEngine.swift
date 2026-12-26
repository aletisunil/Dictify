import CoreML
import FluidAudio
import Foundation
import os

/// The Parakeet TDT models Dictify can run on this Mac.
public enum ParakeetModel: String, CaseIterable, Sendable, Codable, Identifiable {
    case tdtV2 = "parakeet-tdt-0.6b-v2"
    case tdtV3 = "parakeet-tdt-0.6b-v3"

    public var id: String { rawValue }

    /// The Hugging Face repository the CoreML conversion comes from.
    public var repository: String {
        switch self {
        case .tdtV2: return "FluidInference/parakeet-tdt-0.6b-v2-coreml"
        case .tdtV3: return "FluidInference/parakeet-tdt-0.6b-v3-coreml"
        }
    }

    /// The folder FluidAudio keeps the model in, under the models directory.
    /// Taken from FluidAudio, which derives every path from it.
    var folderName: String {
        switch self {
        case .tdtV2: return Repo.parakeetV2.folderName
        case .tdtV3: return Repo.parakeetV3.folderName
        }
    }

    var asrVersion: AsrModelVersion {
        switch self {
        case .tdtV2: return .v2
        case .tdtV3: return .v3
        }
    }
}

/// One transcription by a local model.
public struct ParakeetTranscription: Sendable {
    public let text: String
    /// Mean token confidence, 0...1.
    public let confidence: Float
    /// Time the model took, without loading it.
    public let processingTime: TimeInterval
    /// Time spent loading the model for this call. Zero when it was loaded.
    public let loadTime: TimeInterval
}

public struct ParakeetDownloadProgress: Sendable {
    public enum Phase: Sendable, Equatable {
        case listing
        case downloading(completedFiles: Int, totalFiles: Int)
        /// CoreML compiles each model for this Mac's Neural Engine once,
        /// right after the download. It takes a while on the first run.
        case compiling(String)
    }

    public let fractionCompleted: Double
    public let phase: Phase
}

public enum ParakeetEngineError: LocalizedError, Sendable {
    case notInstalled(ParakeetModel)
    case unsupportedHardware

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let model):
            return "The \(model.rawValue) model is not downloaded."
        case .unsupportedHardware:
            return "Local speech models need a Mac with Apple silicon."
        }
    }
}

/// Downloads, loads and runs Parakeet models. Every model lives in its own
/// folder under `modelsDirectory`, and nothing is downloaded or loaded unless
/// a caller asks for that model.
public actor ParakeetEngine {
    /// The FluidAudio release this package is pinned to (see Package.swift).
    public static let runtimeVersion = "FluidAudio 0.18.6"

    public nonisolated let modelsDirectory: URL
    private var managers: [ParakeetModel: AsrManager] = [:]
    private var loading: [ParakeetModel: Task<AsrManager, Error>] = [:]
    private var downloads: [ParakeetModel: Task<Void, Error>] = [:]
    /// When each model last ran.
    private var lastRun: [ParakeetModel: ContinuousClock.Instant] = [:]
    /// The Neural Engine is slow on its first run after a pause: two to three
    /// times as slow after a few minutes.
    private static let coolDown: Duration = .seconds(30)
    private let logger = Logger(subsystem: "com.dictify.app", category: "localasr")

    public init(modelsDirectory: URL) {
        self.modelsDirectory = modelsDirectory
    }

    public static var isSupportedHardware: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    // MARK: - Files

    public nonisolated func directory(for model: ParakeetModel) -> URL {
        modelsDirectory.appendingPathComponent(model.folderName, isDirectory: true)
    }

    /// True when every file the model needs is on disk. An interrupted
    /// download leaves partial files behind; those do not count.
    public nonisolated func isInstalled(_ model: ParakeetModel) -> Bool {
        AsrModels.modelsExist(at: directory(for: model), version: model.asrVersion)
    }

    /// Bytes the model's folder takes on disk, partial downloads included.
    public nonisolated func diskUsage(of model: ParakeetModel) -> Int64 {
        Self.allocatedSize(of: directory(for: model))
    }

    static func allocatedSize(of url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    // MARK: - Download and removal

    /// Downloads the model and compiles it for this Mac. Returns at once when
    /// it is already installed. A second call for a model that is downloading
    /// waits for the first. Cancelling the calling task stops the download.
    public func download(
        _ model: ParakeetModel,
        progress: @escaping @Sendable (ParakeetDownloadProgress) -> Void
    ) async throws {
        guard Self.isSupportedHardware else { throw ParakeetEngineError.unsupportedHardware }
        if isInstalled(model) { return }
        if let running = downloads[model] {
            try await running.value
            return
        }
        let target = directory(for: model)
        let version = model.asrVersion
        let logger = self.logger
        let task = Task {
            try FileManager.default.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)
            logger.notice("Downloading \(model.rawValue, privacy: .public)")
            _ = try await AsrModels.download(to: target, version: version) { update in
                let phase: ParakeetDownloadProgress.Phase
                switch update.phase {
                case .listing: phase = .listing
                case .downloading(let done, let total): phase = .downloading(completedFiles: done, totalFiles: total)
                case .compiling(let name): phase = .compiling(name)
                }
                progress(ParakeetDownloadProgress(fractionCompleted: update.fractionCompleted, phase: phase))
            }
            try Task.checkCancellation()
            logger.notice("Downloaded \(model.rawValue, privacy: .public)")
        }
        downloads[model] = task
        defer { downloads[model] = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Unloads the model and deletes its files, partial downloads included.
    public func remove(_ model: ParakeetModel) throws {
        downloads[model]?.cancel()
        unload(model)
        let folder = directory(for: model)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        logger.notice("Removed \(model.rawValue, privacy: .public)")
    }

    // MARK: - Loading

    public func isLoaded(_ model: ParakeetModel) -> Bool {
        managers[model] != nil
    }

    /// Loads an installed model into memory. Never downloads: FluidAudio's
    /// loader fetches missing files on its own, so this checks first.
    @discardableResult
    public func load(_ model: ParakeetModel) async throws -> TimeInterval {
        let start = ContinuousClock.now
        _ = try await manager(for: model)
        return Self.seconds(ContinuousClock.now - start)
    }

    public func unload(_ model: ParakeetModel) {
        loading[model]?.cancel()
        loading[model] = nil
        if let manager = managers.removeValue(forKey: model) {
            Task { await manager.cleanup() }
            logger.notice("Unloaded \(model.rawValue, privacy: .public)")
        }
    }

    private func manager(for model: ParakeetModel) async throws -> AsrManager {
        if let manager = managers[model] { return manager }
        if let pending = loading[model] { return try await pending.value }
        guard Self.isSupportedHardware else { throw ParakeetEngineError.unsupportedHardware }
        guard isInstalled(model) else { throw ParakeetEngineError.notInstalled(model) }

        let folder = directory(for: model)
        let version = model.asrVersion
        let logger = self.logger
        let task = Task { () throws -> AsrManager in
            let start = ContinuousClock.now
            let models = try await AsrModels.load(from: folder, version: version)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            logger.notice("Loaded \(model.rawValue, privacy: .public) in \(Self.seconds(ContinuousClock.now - start), privacy: .public)s")
            return manager
        }
        loading[model] = task
        do {
            let manager = try await task.value
            loading[model] = nil
            managers[model] = manager
            return manager
        } catch {
            loading[model] = nil
            throw error
        }
    }

    // MARK: - Transcription

    /// Runs a loaded model on a second of silence when it has not run for a
    /// while. Call it as a recording starts, so that the pause is paid for
    /// while the user speaks. Never loads a model.
    public func warmUp(_ model: ParakeetModel) async {
        guard managers[model] != nil else { return }
        if let last = lastRun[model], ContinuousClock.now - last < Self.coolDown { return }
        guard let run = try? await transcribe([], with: model) else { return }
        logger.notice("Warmed up \(model.rawValue, privacy: .public) in \(Int(run.processingTime * 1000), privacy: .public)ms")
    }

    /// Transcribes 16 kHz mono Float32 samples. Loads the model first when it
    /// is not in memory; that time is reported apart as `loadTime`.
    public func transcribe(_ samples: [Float], with model: ParakeetModel) async throws -> ParakeetTranscription {
        let loadStart = ContinuousClock.now
        let wasLoaded = managers[model] != nil
        let manager = try await manager(for: model)
        let loadTime = wasLoaded ? 0 : Self.seconds(ContinuousClock.now - loadStart)

        // Parakeet rejects clips under 0.3 s. Pad with silence to one second
        // rather than fail: trailing silence does not change the transcript.
        var input = samples
        let minimum = 16_000
        if input.count < minimum {
            input.append(contentsOf: [Float](repeating: 0, count: minimum - input.count))
        }

        let start = ContinuousClock.now
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(input, decoderState: &decoderState)
        lastRun[model] = .now
        return ParakeetTranscription(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            confidence: result.confidence,
            processingTime: Self.seconds(ContinuousClock.now - start),
            loadTime: loadTime
        )
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

extension ParakeetEngine {
    /// Reads an audio file of any common format as 16 kHz mono Float32.
    public static func samples(fromAudioFile url: URL) throws -> [Float] {
        try AudioConverter().resampleAudioFile(url)
    }
}
