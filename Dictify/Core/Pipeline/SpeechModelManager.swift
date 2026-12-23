import Foundation
import LocalASR

/// Downloads, removes and loads the local speech models, and publishes their
/// state for the Speech Models page. Nothing is downloaded unless the user
/// asks. Only the main model is loaded, plus every downloaded model while
/// training mode is on.
@MainActor
final class SpeechModelManager: ObservableObject {
    enum ModelState: Equatable {
        case notDownloaded
        case downloading(fraction: Double, detail: String)

        /// `detail` of the second half, when everything is downloaded and
        /// CoreML compiles it.
        static let optimizingDetail = "Optimizing for this Mac"

        case installed
        /// Files are being deleted, after a cancel or a removal.
        case removing
        /// The download or the load failed. Downloading again fetches what is
        /// missing and loads the model.
        case failed(String)
    }

    @Published private(set) var states: [ParakeetModel: ModelState] = [:]
    /// Bytes each model folder takes, partial downloads included.
    @Published private(set) var diskUsage: [ParakeetModel: Int64] = [:]
    @Published private(set) var loaded: Set<ParakeetModel> = []
    @Published private(set) var loading: Set<ParakeetModel> = []

    nonisolated let engine: ParakeetEngine
    /// Running downloads. The token tells a finishing download whether it is
    /// still the current one, or was cancelled and replaced.
    private var downloads: [ParakeetModel: (token: UUID, task: Task<Void, Never>)] = [:]
    private var prepareTask: Task<Void, Never>?

    init(modelsDirectory: URL = Constants.Storage.speechModelsDirectory) {
        engine = ParakeetEngine(modelsDirectory: modelsDirectory)
        refreshDisk()
    }

    var modelsDirectory: URL { engine.modelsDirectory }

    var isSupported: Bool { ParakeetEngine.isSupportedHardware }

    func state(of model: ParakeetModel) -> ModelState {
        states[model] ?? .notDownloaded
    }

    func isInstalled(_ model: ParakeetModel) -> Bool {
        state(of: model) == .installed
    }

    /// True when the provider can transcribe now: the cloud always can (the
    /// API key is checked when it is used), a local model once installed.
    func isAvailable(_ provider: TranscriptionProvider) -> Bool {
        guard let model = provider.parakeetModel else { return true }
        return isInstalled(model)
    }

    var totalDiskUsage: Int64 { diskUsage.values.reduce(0, +) }

    /// Reads what is on disk. Leaves models that are downloading or being
    /// removed alone: their files are in flux.
    func refreshDisk() {
        for model in ParakeetModel.allCases {
            diskUsage[model] = engine.diskUsage(of: model)
            if downloads[model] != nil || state(of: model) == .removing { continue }
            states[model] = engine.isInstalled(model) ? .installed : .notDownloaded
        }
    }

    // MARK: - Download and removal

    func download(_ model: ParakeetModel) {
        guard downloads[model] == nil, state(of: model) != .removing else { return }
        states[model] = .downloading(fraction: 0, detail: "Starting")
        Log.pipeline.notice("Speech model download started: \(model.rawValue, privacy: .public)")
        let token = UUID()
        // Progress arrives on FluidAudio's queue; hop to the main actor.
        let report: @Sendable (ParakeetDownloadProgress) -> Void = { [weak self] progress in
            Task { @MainActor in self?.applyProgress(progress, for: model, token: token) }
        }
        let task = Task { [weak self, engine] in
            do {
                try await engine.download(model, progress: report)
                self?.downloadEnded(model, token: token, error: nil)
            } catch {
                self?.downloadEnded(model, token: token, error: error)
            }
        }
        downloads[model] = (token, task)
    }

    private func downloadEnded(_ model: ParakeetModel, token: UUID, error: Error?) {
        // A cancelled download is cleaned up by cancelDownload.
        guard downloads[model]?.token == token else { return }
        downloads[model] = nil
        if let error {
            Log.pipeline.error("Speech model download failed: \(model.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            states[model] = .failed(error.localizedDescription)
            diskUsage[model] = engine.diskUsage(of: model)
            return
        }
        Log.pipeline.notice("Speech model download finished: \(model.rawValue, privacy: .public)")
        refreshDisk()
        prepareForCurrentSettings()
    }

    /// Stops a download and deletes what it fetched so far.
    func cancelDownload(_ model: ParakeetModel) {
        guard let download = downloads.removeValue(forKey: model) else { return }
        download.task.cancel()
        states[model] = .removing
        Task {
            // Delete only once the download has stopped writing.
            await download.task.value
            await deleteFiles(of: model)
            Log.pipeline.notice("Speech model download cancelled: \(model.rawValue, privacy: .public)")
        }
    }

    /// Deletes the model. If it was the main model, Dictify goes back to
    /// Whisper so the next dictation still works.
    func remove(_ model: ParakeetModel, settings: DictifySettings) async {
        guard downloads[model] == nil, state(of: model) != .removing else { return }
        if settings.transcriptionProvider.parakeetModel == model {
            settings.transcriptionProvider = .default
        }
        states[model] = .removing
        await engine.unload(model)
        loaded.remove(model)
        await deleteFiles(of: model)
        Log.pipeline.notice("Speech model removed: \(model.rawValue, privacy: .public)")
    }

    private func deleteFiles(of model: ParakeetModel) async {
        do {
            try await engine.remove(model)
        } catch {
            Log.pipeline.error("Speech model removal failed: \(error.localizedDescription, privacy: .public)")
        }
        states[model] = nil
        refreshDisk()
    }

    private func applyProgress(_ progress: ParakeetDownloadProgress, for model: ParakeetModel, token: UUID) {
        // A late progress report must not undo a finish or a cancel.
        guard downloads[model]?.token == token else { return }
        let detail: String
        switch progress.phase {
        case .listing:
            detail = "Preparing"
        case .downloading:
            // The file count is not shown: FluidAudio revises the total as it
            // lists files, so it jumps (7 of 23, then 8 of 22).
            detail = "Downloading"
        case .compiling:
            detail = ModelState.optimizingDetail
        }
        states[model] = .downloading(fraction: progress.fractionCompleted, detail: detail)
        diskUsage[model] = engine.diskUsage(of: model)
    }

    // MARK: - Loading

    /// Loads the installed models the settings use and unloads the rest, so
    /// the first dictation does not wait for a load. Call at launch and
    /// whenever the main model or training mode changes.
    func prepareForCurrentSettings() {
        let settings = DictifySettings()
        let wanted: Set<ParakeetModel> = settings.trainingDataCollectionEnabled
            ? Set(ParakeetModel.allCases)
            : Set([settings.transcriptionProvider.parakeetModel].compactMap { $0 })
        prepareTask?.cancel()
        prepareTask = Task { [weak self, engine] in
            for model in ParakeetModel.allCases where !wanted.contains(model) {
                await engine.unload(model)
                self?.loaded.remove(model)
            }
            for model in ParakeetModel.allCases where wanted.contains(model) && engine.isInstalled(model) {
                guard !Task.isCancelled else { return }
                if await engine.isLoaded(model) {
                    self?.loaded.insert(model)
                    continue
                }
                self?.loading.insert(model)
                do {
                    let seconds = try await engine.load(model)
                    self?.loaded.insert(model)
                    Log.pipeline.notice("Speech model loaded: \(model.rawValue, privacy: .public) in \(seconds, privacy: .public)s")
                } catch {
                    Log.pipeline.error("Speech model load failed: \(model.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    // Not when the load was called off, for another model or
                    // for a removal.
                    if !Task.isCancelled, self?.state(of: model) == .installed {
                        self?.states[model] = .failed(error.localizedDescription)
                    }
                }
                self?.loading.remove(model)
            }
        }
    }
}
