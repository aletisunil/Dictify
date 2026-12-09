import AVFoundation
import AppKit
import SwiftUI

/// Where training mode's recordings are reviewed and exported: the user
/// listens, corrects the text to exactly what was said, and verifies it.
/// Only verified text becomes ground truth. Training mode itself is turned
/// on in Experimental.
struct TrainingDataView: View {
    @ObservedObject var store: TrainingDataStore

    @AppStorage(DictifySettings.Keys.trainingDataCollectionEnabled) private var collectionEnabled = false
    @StateObject private var player = SamplePlayer()
    @State private var filter: Filter = .all
    @State private var expanded: Set<UUID> = []
    @State private var confirmDeleteAll = false
    @State private var exportMessage: String?
    @State private var exportError: String?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case review = "To Review"
        case verified = "Verified"
        case excluded = "Excluded"
        var id: String { rawValue }
    }

    private var filtered: [TrainingSample] {
        store.samples.filter { sample in
            switch filter {
            case .all: return true
            case .review: return sample.eligibility == .needsReview
            case .verified: return sample.annotation.status == .verified
            case .excluded:
                if case .excluded = sample.eligibility { return true }
                return false
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                collectionCard
                statsRow
                if let error = store.lastError {
                    HomeBanner(icon: "exclamationmark.triangle.fill", tint: .appAlert, title: "Something went wrong", message: error)
                }
                if let exportError {
                    HomeBanner(icon: "exclamationmark.triangle.fill", tint: .appAlert, title: "Export failed", message: exportError)
                }
                if let exportMessage {
                    HomeBanner(icon: "checkmark.circle.fill", tint: .appReady, title: "Dataset exported", message: exportMessage)
                }
                toolbar
                samplesList
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .scrollEdgeFade()
        .background(Color.appWindowBackground)
        .onDisappear { player.stop() }
        .confirmationDialog("Delete all training data?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete \(store.samples.count) Recordings", role: .destructive) {
                player.stop()
                store.deleteAll()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every recording, transcript and review is deleted from this Mac. This cannot be undone.")
        }
    }

    // MARK: - Header

    private var collectionCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: collectionEnabled ? "record.circle" : "pause.circle")
                .font(.system(size: 18))
                .foregroundStyle(collectionEnabled ? Color.appAlert : Color.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(collectionEnabled ? "Training mode is on" : "Training mode is off")
                    .font(.system(size: 13, weight: .semibold))
                Text(collectionEnabled
                     ? "Every dictation is saved here with what each model heard and how long each step took."
                     : "Turn on training mode in Experimental to start collecting recordings.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    bullet("Stored only on this Mac. Audio and raw transcripts are never changed; your corrections are saved separately.")
                    bullet("Refined text is never used as ground truth: refinement rewords, removes fillers and expands snippets. Only text you verify counts.")
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.appCardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.appHairline, lineWidth: 1))
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("•").foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statsRow: some View {
        HStack(spacing: 10) {
            StatCard(icon: "waveform", title: "Recordings", value: "\(store.samples.count)",
                     subtitle: Self.duration(store.samples.reduce(0) { $0 + $1.info.durationSeconds }))
            StatCard(icon: "checkmark.seal", title: "Verified", value: "\(store.verifiedCount)",
                     subtitle: "\(store.samples.filter { $0.eligibility == .needsReview }.count) to review")
            StatCard(icon: "graduationcap", title: "Ready for training", value: "\(store.eligibleCount)",
                     subtitle: Self.duration(store.eligibleDuration))
            StatCard(icon: "internaldrive", title: "Storage", value: TranscriptionSettingsView.bytes(store.totalBytes),
                     subtitle: "on this Mac")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer()

            Button {
                export()
            } label: {
                Label("Export…", systemImage: "square.and.arrow.up")
            }
            .controlSize(.small)
            .disabled(store.samples.isEmpty)
            .help("Writes every recording's audio with a spreadsheet (samples.csv) of what each model heard and how long it took, plus a NeMo manifest of the verified ones.")

            Button {
                try? FileManager.default.createDirectory(at: store.samplesDirectory, withIntermediateDirectories: true)
                NSWorkspace.shared.activateFileViewerSelecting([store.samplesDirectory])
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            .controlSize(.small)

            Button(role: .destructive) {
                confirmDeleteAll = true
            } label: {
                Label("Delete All", systemImage: "trash")
            }
            .controlSize(.small)
            .disabled(store.samples.isEmpty)
        }
    }

    // MARK: - Samples

    @ViewBuilder
    private var samplesList: some View {
        if !store.hasLoaded {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30)
        } else if filtered.isEmpty {
            EmptyStateCard(
                icon: store.samples.isEmpty ? "waveform.badge.plus" : "line.3.horizontal.decrease.circle",
                title: store.samples.isEmpty ? "No recordings yet" : "Nothing here",
                subtitle: store.samples.isEmpty
                    ? (collectionEnabled ? "Dictate as usual. Each dictation appears here for review." : "Turn on training mode in Experimental, then dictate as usual.")
                    : "No recordings match this filter."
            )
        } else {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(filtered) { sample in
                    TrainingSampleRow(
                        sample: sample,
                        store: store,
                        player: player,
                        isExpanded: Binding(
                            get: { expanded.contains(sample.id) },
                            set: { if $0 { expanded.insert(sample.id) } else { expanded.remove(sample.id) } }
                        )
                    )
                }
            }
        }
    }

    private func export() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Choose where to put the dataset folder."
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        do {
            let result = try store.export(into: parent)
            exportMessage = "\(result.sampleCount) recordings, \(result.trainingCount) of them verified, written to \(result.folder.path). Open samples.csv to see every model side by side."
            exportError = nil
            NSWorkspace.shared.activateFileViewerSelecting([result.folder])
        } catch {
            exportMessage = nil
            exportError = error.localizedDescription
            Log.storage.error("Dataset export failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) s of audio" }
        if total < 3600 { return "\(total / 60) min \(total % 60) s of audio" }
        return "\(total / 3600) h \((total % 3600) / 60) min of audio"
    }
}

// MARK: - One recording

private struct TrainingSampleRow: View {
    let sample: TrainingSample
    @ObservedObject var store: TrainingDataStore
    @ObservedObject var player: SamplePlayer
    @Binding var isExpanded: Bool

    @State private var draft = ""
    @State private var exclusionReason = ""
    @State private var askingExclusionReason = false
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if isExpanded {
                Divider()
                transcripts
                refinement
                groundTruthEditor
            } else {
                Text(sample.suggestedGroundTruth.isEmpty ? "No transcript" : sample.suggestedGroundTruth)
                    .font(.system(size: 13))
                    .foregroundStyle(sample.suggestedGroundTruth.isEmpty ? .secondary : .primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.appCardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.appHairline, lineWidth: 1))
        .onAppear { draft = sample.suggestedGroundTruth }
        .onChange(of: sample.annotation) { _, _ in draft = sample.suggestedGroundTruth }
        .onChange(of: sample.transcripts) { _, _ in
            if sample.annotation.verifiedText == nil { draft = sample.suggestedGroundTruth }
        }
        .confirmationDialog("Delete this recording?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if player.playingID == sample.id { player.stop() }
                store.delete(sample.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its audio, transcripts and review are deleted from this Mac.")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                player.toggle(sample)
            } label: {
                Image(systemName: player.playingID == sample.id ? "stop.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.appAccent.opacity(0.14)))
                    .foregroundStyle(Color.appAccent)
            }
            .buttonStyle(.plain)
            .help(player.playingID == sample.id ? "Stop" : "Play recording")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(sample.info.recordedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                        .font(.system(size: 12, weight: .medium))
                    Text("·").foregroundStyle(.tertiary)
                    Text(String(format: "%.1f s", sample.info.durationSeconds))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if let primary = TranscriptionProvider(rawValue: sample.info.primaryProvider) {
                        Text("·").foregroundStyle(.tertiary)
                        Text(primary.shortName)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    if let total = sample.refinement?.totalLatencyMs {
                        Text("·").foregroundStyle(.tertiary)
                        Text(String(format: "inserted in %.2f s", Double(total) / 1000))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .help("From the end of the recording to the text being inserted")
                    }
                }
                if case .excluded(let reasons) = sample.eligibility {
                    Text(reasons.joined(separator: " · "))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            StatusBadge(eligibility: sample.eligibility, verified: sample.annotation.status == .verified)

            Button {
                withMotionAnimation(.easeOut(duration: 0.12)) { isExpanded.toggle() }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(isExpanded ? "Collapse" : "Review this recording")
        }
    }

    private var transcripts: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("What each model heard")
            if sample.transcripts.isEmpty {
                Text("Waiting for transcription…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            ForEach(sample.transcripts, id: \.provider) { transcript in
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(transcript.providerValue?.shortName ?? transcript.provider)
                            .font(.system(size: 11, weight: .semibold))
                        Text("\(transcript.role == .primary ? "inserted" : "background") · \(transcript.latencyMs) ms")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(width: 104, alignment: .leading)

                    if let text = transcript.text {
                        Text(text)
                            .font(.system(size: 12))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Use") { draft = text }
                            .controlSize(.small)
                            .help("Start the verified transcript from this text")
                    } else {
                        Text(transcript.error ?? "No text")
                            .font(.system(size: 12))
                            .italic()
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
            }
        }
    }

    @ViewBuilder
    private var refinement: some View {
        if let refinement = sample.refinement {
            VStack(alignment: .leading, spacing: 4) {
                sectionLabel(refinement.latencyMs.map { "AI refined · \($0) ms · reference only, never ground truth" }
                             ?? "AI refined · reference only, never ground truth")
                Text(refinementSummary(refinement))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func refinementSummary(_ refinement: RefinementRecord) -> String {
        switch refinement.status {
        case .refined:
            return refinement.finalText ?? refinement.output ?? ""
        case .guardRejected:
            return "Model output rejected by the output guard; the transcript was inserted. Model said: \(refinement.output ?? "")"
        case .failed:
            return "Refinement failed (\(refinement.error ?? "unknown error")); the transcript was inserted."
        case .skippedShortUtterance:
            return "Not refined: short utterance with nothing to clean up."
        case .disabled:
            return "Not refined: AI refinement is off."
        case .notReached:
            return "Not refined: the main model returned no text."
        }
    }

    private var groundTruthEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel(sample.annotation.status == .verified ? "Verified transcript" : "What was actually said")
            TextEditor(text: $draft)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .frame(minHeight: 54)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            Text("Type exactly the words you said, including fillers and repeats. Leave out snippet expansions and rewording.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            if askingExclusionReason {
                HStack(spacing: 8) {
                    TextField("Reason (optional), e.g. background noise", text: $exclusionReason)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit(confirmExclusion)
                    Button("Exclude", action: confirmExclusion).controlSize(.small)
                    Button("Cancel") { askingExclusionReason = false }.controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .help("Delete this recording")

                if sample.annotation.excluded {
                    Button("Include Again") { store.include(sample.id) }.controlSize(.small)
                } else if !askingExclusionReason {
                    Button("Exclude…") { askingExclusionReason = true }
                        .controlSize(.small)
                        .help("Keep this recording out of training, for example for noise or a wrong transcript you cannot fix.")
                }

                Spacer()

                if sample.annotation.status == .verified {
                    Button("Unverify") { store.unverify(sample.id) }.controlSize(.small)
                }
                Button(sample.annotation.status == .verified ? "Save Changes" : "Verify") {
                    store.verify(sample.id, text: draft)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }

    private var canSave: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return sample.annotation.status != .verified || trimmed != sample.annotation.verifiedText
    }

    private func confirmExclusion() {
        store.exclude(sample.id, reason: exclusionReason)
        exclusionReason = ""
        askingExclusionReason = false
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
            .tracking(0.4)
    }
}

private struct StatusBadge: View {
    let eligibility: TrainingSample.Eligibility
    let verified: Bool

    var body: some View {
        let (label, tint): (String, Color) = {
            switch eligibility {
            case .eligible: return ("Ready", .appReady)
            case .needsReview: return ("To review", .appWorking)
            case .excluded: return (verified ? "Verified, excluded" : "Excluded", .secondary)
            }
        }()
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.13)))
    }
}

// MARK: - Playback

/// Plays one recording at a time.
@MainActor
final class SamplePlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingID: UUID?
    private var player: AVAudioPlayer?

    func toggle(_ sample: TrainingSample) {
        if playingID == sample.id {
            stop()
            return
        }
        stop()
        do {
            let player = try AVAudioPlayer(contentsOf: sample.audioURL)
            player.delegate = self
            player.play()
            self.player = player
            playingID = sample.id
        } catch {
            Log.storage.error("Recording playback failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
