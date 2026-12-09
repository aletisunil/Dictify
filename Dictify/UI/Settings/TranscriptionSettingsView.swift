import AppKit
import LocalASR
import SwiftUI

/// Everything about how speech becomes text: the speech model, AI
/// refinement, and the local model downloads. Refinement, dictionary and
/// snippets work the same whichever model transcribes.
struct TranscriptionSettingsView: View {
    @ObservedObject var models: SpeechModelManager
    let settings: DictifySettings

    @AppStorage(DictifySettings.Keys.transcriptionProvider) private var providerRaw = TranscriptionProvider.default.rawValue
    @AppStorage("refinementEnabled") private var refinementEnabled: Bool = true
    @AppStorage("refinementSpeedMode") private var refinementSpeedMode: String = "quality"
    @AppStorage("appAwareToneEnabled") private var appAwareToneEnabled: Bool = true
    @AppStorage("fieldContextEnabled") private var fieldContextEnabled: Bool = true
    @AppStorage("learnFromCorrectionsEnabled") private var learnFromCorrectionsEnabled: Bool = true
    @State private var modelPendingRemoval: ParakeetModel?

    private var provider: TranscriptionProvider {
        TranscriptionProvider(rawValue: providerRaw) ?? .default
    }

    var body: some View {
        Form {
            transcriptionSection
            refinementSection
            localModelsSection
        }
        .formStyle(.grouped)
        .creamFormBackground()
        .scrollEdgeFade()
        .onAppear { models.refreshDisk() }
        .onChange(of: providerRaw) { _, _ in models.prepareForCurrentSettings() }
        .confirmationDialog(
            removalTitle,
            isPresented: Binding(get: { modelPendingRemoval != nil }, set: { if !$0 { modelPendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                guard let model = modelPendingRemoval else { return }
                Task { await models.remove(model, settings: settings) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removalMessage)
        }
    }

    // MARK: - Transcription model

    private var transcriptionSection: some View {
        Section {
            ForEach(TranscriptionProvider.allCases) { option in
                providerRow(option)
            }
            Text("AI refinement, your dictionary and snippets work the same with every model. Only Whisper uses the dictionary while it listens; the local models get it during refinement.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Speech Model")
        }
        .creamFormRow()
    }

    // MARK: - AI refinement

    private var refinementSection: some View {
        Section("AI Refinement") {
            Toggle("AI Text Refinement", isOn: $refinementEnabled)
            Text("When enabled, transcriptions are cleaned up by AI to remove fillers, fix punctuation, and resolve backtracks.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Text("Refinement Model")
                Spacer()
                Picker("", selection: $refinementSpeedMode) {
                    Text("GPT-OSS 120B (Quality)").tag("quality")
                    Text("GPT-OSS 20B (Fast)").tag("fast")
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            .disabled(!refinementEnabled)

            Text(refinementSpeedMode == "fast"
                 ? "GPT-OSS 20B — quicker, lighter cleanup."
                 : "GPT-OSS 120B — best cleanup, a bit slower.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Match tone to the app", isOn: $appAwareToneEnabled)
                .disabled(!refinementEnabled)
            Text("Adjusts formality to fit the app or website you're dictating into: laid out as an email in Mail or Gmail, casual in Slack, literal for code.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Use text around the cursor", isOn: $fieldContextEnabled)
                .disabled(!refinementEnabled)
            Text("Sends nearby text from the field you're dictating into, so cleanup can continue your sentence and match names. Never reads password fields or terminals.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Learn from corrections", isOn: $learnFromCorrectionsEnabled)
            Text("When you fix a misheard name or term right after dictating, Dictify adds it to your dictionary. The text you edit never leaves your Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .creamFormRow()
    }

    private func providerRow(_ option: TranscriptionProvider) -> some View {
        let available = models.isAvailable(option)
        let selected = option == provider
        return Button {
            guard available else { return }
            providerRaw = option.rawValue
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Color.appAccent : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(option.displayName)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        LocationBadge(provider: option)
                    }
                    Text(available ? option.summary : "\(option.summary) Download it below to use it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .opacity(available ? 1 : 0.55)
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Local models

    private var localModelsSection: some View {
        Section {
            if !models.isSupported {
                Label("Local models need a Mac with Apple silicon.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(ParakeetModel.allCases) { model in
                localModelRow(model)
            }
            HStack {
                Text("Storage used")
                Spacer()
                Text(models.totalDiskUsage == 0 ? "None" : Self.bytes(models.totalDiskUsage))
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                Button("Show in Finder") {
                    try? FileManager.default.createDirectory(at: models.modelsDirectory, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([models.modelsDirectory])
                }
                .controlSize(.small)
            }
        } header: {
            Text("Local Models")
        } footer: {
            Text("Downloaded from Hugging Face (FluidInference CoreML conversions of NVIDIA Parakeet) only when you choose Download. Audio never leaves this Mac when a local model transcribes.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .creamFormRow()
    }

    @ViewBuilder
    private func localModelRow(_ model: ParakeetModel) -> some View {
        let provider = TranscriptionProvider(parakeetModel: model)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider?.displayName ?? model.rawValue)
                        .font(.system(size: 13))
                    Text(statusLine(for: model))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                modelActions(model)
            }
            if case .downloading(let fraction, _) = models.state(of: model) {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(Color.appAccent)
            }
            if case .failed(let message) = models.state(of: model) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.appAlert)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func modelActions(_ model: ParakeetModel) -> some View {
        switch models.state(of: model) {
        case .notDownloaded, .failed:
            Button("Download") { models.download(model) }
                .controlSize(.small)
                .disabled(!models.isSupported)
        case .downloading:
            Button("Cancel") { models.cancelDownload(model) }
                .controlSize(.small)
        case .installed:
            Button("Remove") { modelPendingRemoval = model }
                .controlSize(.small)
        case .removing:
            ProgressView()
                .controlSize(.small)
        }
    }

    private func statusLine(for model: ParakeetModel) -> String {
        let languages = model == .tdtV2 ? "English" : "25 languages"
        switch models.state(of: model) {
        case .notDownloaded:
            return "\(languages) · about \(model == .tdtV2 ? "470" : "490") MB download"
        case .failed:
            return "\(languages) · download failed"
        case .downloading(let fraction, let detail):
            return "\(detail) · \(Int((fraction * 100).rounded()))%"
        case .removing:
            return "\(languages) · removing"
        case .installed:
            let size = Self.bytes(models.diskUsage[model] ?? 0)
            if models.loading.contains(model) { return "\(languages) · \(size) · loading" }
            if models.loaded.contains(model) { return "\(languages) · \(size) · ready" }
            return "\(languages) · \(size) · downloaded"
        }
    }

    private var removalTitle: String {
        guard let model = modelPendingRemoval, let provider = TranscriptionProvider(parakeetModel: model) else { return "" }
        return "Remove \(provider.displayName)?"
    }

    private var removalMessage: String {
        guard let model = modelPendingRemoval else { return "" }
        let size = Self.bytes(models.diskUsage[model] ?? 0)
        if provider.parakeetModel == model {
            return "This frees \(size). It is your transcription model, so Dictify goes back to Whisper. You can download it again later."
        }
        return "This frees \(size). You can download it again later."
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

/// "Cloud" or "Local" pill next to a model name.
struct LocationBadge: View {
    let provider: TranscriptionProvider

    var body: some View {
        Text(provider.locationLabel)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(provider.isLocal ? Color.appReady : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(
                Capsule().fill((provider.isLocal ? Color.appReady : Color.primary).opacity(0.12))
            )
    }
}
