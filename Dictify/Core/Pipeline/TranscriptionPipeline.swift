import AppKit
import Foundation
import LocalASR
import os

/// Main-actor-isolated Timer wrapper. Owning the `Timer` here (rather than on
/// the pipeline actor via `nonisolated(unsafe)`) guarantees all Timer
/// interaction stays on the main run loop, which Timer requires.
@MainActor
final class ElapsedTimer {
    private var timer: Timer?

    func start(onTick: @escaping @MainActor @Sendable () -> Void) {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                onTick()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    deinit {
        MainActor.assumeIsolated {
            stop()
        }
    }
}

actor TranscriptionPipeline {
    private let appState: AppState
    private let audioEngine: AudioEngine
    /// Set once the VoiceStick link is up. Absent until then, and a dictation
    /// asked to use it falls back to the microphone rather than recording silence.
    private var stickCapture: AudioCaptureSource?
    /// The source this dictation is recording from. Chosen in `startRecording`
    /// and read by every stop, cancel and interruption path, so audio is always
    /// collected from the same place it was opened.
    private var activeSource: AudioCaptureSource
    private let groqClient: GroqClient
    private let transcriber: SpeechTranscriber
    private let gptOssService: GPTOssService
    /// Writes training data when the user has turned collection on.
    private let trainingRecorder: TrainingDataRecorder
    private let accessibilityInserter: AccessibilityInserter
    private let clipboardPaster: ClipboardPaster
    private let dictionaryStore: DictionaryStore
    private let snippetStore: SnippetStore
    private let historyStore: HistoryStore
    private let statsStore: StatsStore
    private let settings: DictifySettings
    private let elapsedTimer: ElapsedTimer
    private let mediaController: MediaPlaybackController

    private var maxRecordingTask: Task<Void, Never>?
    /// Monotonic token identifying the latest start/stop/cancel/interruption
    /// transition. `startRecording` snapshots it and re-checks after suspension
    /// points: a mismatch means another transition interleaved via actor
    /// reentrancy and now owns the pipeline state.
    private var startGeneration = 0
    /// True from the moment a start is accepted until that recording is
    /// stopped, cancelled or interrupted. A press during processing is refused
    /// by `startRecording` and opens nothing, so its release has nothing to
    /// cancel.
    private var recordingIsOpen = false
    /// Inputs `startRecording` needs from the main actor, snapshotted in a
    /// single hop so the hotkey→capture path pays one context switch, not four.
    private struct StartContext {
        /// What `TargetContextReader` needs; nil when both context settings
        /// are off or no app is frontmost.
        let targetRequest: TargetContextReader.Request?
        /// The app to watch for corrections after insertion; nil when
        /// learning is off or no other app is frontmost.
        let correctionTarget: CorrectionWatcher.Target?
        let preferredDeviceUID: String
        let provider: TranscriptionProvider
        /// Groq will be asked to transcribe or refine this dictation.
        let usesGroq: Bool
    }
    /// The app (and, in a browser, website) focused when this dictation
    /// started, plus the text around its cursor - where the text will be
    /// inserted. Read at start because focus can move by insertion time, and
    /// in the background because every AX read is IPC into the target app.
    /// Awaited once transcription is done.
    private var targetContextTask: Task<TargetContext, Never>?
    private var correctionTarget: CorrectionWatcher.Target?
    /// Watches the last insertion for the user's corrections. The next
    /// dictation cancels it, which ends the watch with what it has seen.
    private var correctionWatchTask: Task<Void, Never>?
    /// Counts dictations that got past start. A dictation still processing
    /// when a newer one has started must not start a correction watch: the
    /// newer one already ended the previous watch and may insert into the
    /// same field.
    private var dictationCount = 0
    /// When the running capture started; the training data timestamp.
    private var recordingStartedAt: Date?

    init(appState: AppState,
         keychainManager: KeychainManager,
         dictionaryStore: DictionaryStore,
         snippetStore: SnippetStore,
         historyStore: HistoryStore,
         statsStore: StatsStore,
         mediaController: MediaPlaybackController,
         parakeetEngine: ParakeetEngine,
         trainingRecorder: TrainingDataRecorder) {
        self.appState = appState
        let audioEngine = AudioEngine()
        self.audioEngine = audioEngine
        self.activeSource = audioEngine
        self.groqClient = GroqClient(keychainManager: keychainManager)
        self.transcriber = SpeechTranscriber(whisper: WhisperService(client: groqClient), engine: parakeetEngine)
        self.trainingRecorder = trainingRecorder
        self.gptOssService = GPTOssService(client: groqClient)
        self.accessibilityInserter = AccessibilityInserter()
        self.clipboardPaster = ClipboardPaster()
        self.dictionaryStore = dictionaryStore
        self.snippetStore = snippetStore
        self.historyStore = historyStore
        self.statsStore = statsStore
        self.settings = appState.settings
        self.elapsedTimer = MainActor.assumeIsolated { ElapsedTimer() }
        // Injected (not created here) so AppDelegate can reach it for the
        // best-effort media resume on app termination.
        self.mediaController = mediaController
    }

    func setStickCapture(_ source: AudioCaptureSource?) {
        stickCapture = source
    }

    /// See `AudioEngine.prewarm()` — called once at launch after permissions
    /// are confirmed so the first hotkey trigger skips the CoreAudio cold start.
    func prewarm() {
        audioEngine.prewarm()
    }

    func startRecording(from choice: AudioSourceChoice = .microphone) async {
        // Either source being live means a dictation is already running.
        guard !audioEngine.isRecording, !(stickCapture?.isRecording ?? false) else {
            return
        }
        startGeneration &+= 1
        let generation = startGeneration

        // Single main-actor hop: validate state, snapshot everything the start
        // needs, and optimistically show the recording UI. The indicator must
        // not wait on CoreAudio — engine start (especially a Bluetooth route
        // switch) can take hundreds of ms, and that lag reads as hotkey lag.
        let context: StartContext? = await MainActor.run {
            switch appState.pipelineState {
            case .idle, .error:
                // Entering .recording also resets a stale error (e.g. 400 from
                // the previous attempt) so the next activation isn't blocked.
                appState.pipelineState = .recording
                appState.meter.reset()

                // Snapshot the app being dictated into now — focus may move to
                // Dictify's UI or elsewhere before insertion time. NSWorkspace
                // is main-thread only; the AX reads happen later, off-main.
                let includeWebsite = settings.appAwareToneEnabled
                let includeField = settings.fieldContextEnabled
                var targetRequest: TargetContextReader.Request?
                var correctionTarget: CorrectionWatcher.Target?
                if let app = NSWorkspace.shared.frontmostApplication,
                   app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    if includeWebsite || includeField {
                        targetRequest = TargetContextReader.Request(
                            pid: app.processIdentifier,
                            bundleID: app.bundleIdentifier,
                            appName: app.localizedName,
                            includeWebsite: includeWebsite,
                            includeField: includeField
                        )
                    }
                    if settings.learnFromCorrectionsEnabled {
                        correctionTarget = CorrectionWatcher.Target(pid: app.processIdentifier, bundleID: app.bundleIdentifier)
                    }
                }
                return StartContext(
                    targetRequest: targetRequest,
                    correctionTarget: correctionTarget,
                    preferredDeviceUID: settings.selectedInputDeviceUID,
                    provider: settings.transcriptionProvider,
                    usesGroq: appState.hasAPIKeyConfigured
                        && (settings.refinementEnabled || settings.transcriptionProvider.parakeetModel == nil)
                )
            default:
                return nil
            }
        }
        guard let context else {
            return
        }

        guard generation == startGeneration else {
            // A stop/cancel interleaved during the hop above. If its idle-write
            // ran before our optimistic .recording write nothing else will
            // clear it, so do it here; if it ran after, the guard below makes
            // this a no-op.
            await MainActor.run {
                if case .recording = appState.pipelineState {
                    appState.pipelineState = .idle
                    appState.meter.reset()
                }
            }
            return
        }

        recordingIsOpen = true
        targetContextTask?.cancel()
        targetContextTask = context.targetRequest.map { request in
            Task.detached { await TargetContextReader.read(request) }
        }
        correctionTarget = context.correctionTarget
        // The user has moved on to a new dictation: end the previous watch
        // before this one can insert anything into the same field.
        dictationCount &+= 1
        correctionWatchTask?.cancel()
        correctionWatchTask = nil

        // Pause system media before capture opens the mic, so playback never
        // bleeds into the front of the recording. This is a pipe write to the
        // already-running media helper, so it costs nothing on this path and
        // no longer has to be deferred until after the recording cue.
        await mediaController.pauseForDictation()
        // Let go again already: do not open the microphone at all.
        guard generation == startGeneration else {
            await resumeMediaIfNeeded()
            return
        }

        if choice == .stick, let stickCapture {
            activeSource = stickCapture
        } else {
            if choice == .stick {
                Log.pipeline.notice("VoiceStick asked for but not connected - using the microphone")
            }
            activeSource = audioEngine
        }

        do {
            // Async: a Bluetooth route settle can suspend here, so stop/cancel
            // may interleave — the engine aborts via its own captureGeneration,
            // and the check below unwinds anything they couldn't see yet.
            try await activeSource.startCapture(
                preferredDeviceUID: context.preferredDeviceUID,
                levelCallback: { [weak appState] levels in
                    appState?.meter.levels = levels
                },
                onInterruption: { [weak self] reason in
                    guard let self = self else { return }
                    Task { await self.handleInterruption(reason) }
                }
            )
            guard generation == startGeneration else {
                activeSource.stopCapture()
                await resumeMediaIfNeeded()
                return
            }
            recordingStartedAt = Date()
            scheduleMaxDurationStop()
            warmUp(context.provider, groq: context.usesGroq)

            // UI is already showing; the Tink stays truthful — it means "mic
            // is live, start talking", which matters on the Bluetooth retry
            // path where capture start can lag the indicator.
            await MainActor.run {
                appState.playSound("Tink")
            }
            await startElapsedTimer()
        } catch {
            // A stop/cancel ended this start. It has cleaned up and owns the
            // state now, and a newer dictation may be recording already.
            guard generation == startGeneration else {
                await resumeMediaIfNeeded()
                return
            }
            activeSource.stopCapture()
            cancelMaxDurationStop()
            await resumeMediaIfNeeded()
            Log.pipeline.error("Failed to start capture: \(error.localizedDescription, privacy: .public)")
            guard generation == startGeneration else { return }
            recordingIsOpen = false
            let message = (error as? AudioEngineError)?.indicatorMessage ?? "Microphone unavailable"
            await MainActor.run {
                appState.pipelineState = .error(message)
                appState.meter.reset()
                appState.playSound("Basso")
            }
        }
    }

    /// Gets the model and the connection ready while the user speaks. Both
    /// are slow on the first use after a pause.
    private func warmUp(_ provider: TranscriptionProvider, groq: Bool) {
        let transcriber = transcriber
        let groqClient = groqClient
        Task.detached { await transcriber.warmUp(provider) }
        if groq { Task.detached { await groqClient.warmUp() } }
    }

    func stopRecording() async {
        startGeneration &+= 1
        recordingIsOpen = false
        guard activeSource.isRecording else {
            await stopElapsedTimer()
            await resumeMediaIfNeeded()
            await MainActor.run {
                if case .recording = appState.pipelineState {
                    appState.pipelineState = .idle
                    appState.meter.reset()
                }
            }
            return
        }
        await finishRecording()
    }

    /// Collects the audio of the capture that ends now and sends it on to
    /// transcription.
    private func finishRecording() async {
        cancelMaxDurationStop()
        await stopElapsedTimer()

        let duration = activeSource.recordingDuration
        let pcmData = activeSource.stopCapture()
        let inputSource = activeSource === audioEngine ? "microphone" : "voicestick"
        let recordedAt = recordingStartedAt ?? Date().addingTimeInterval(-duration)
        recordingStartedAt = nil

        // Resume media as soon as capture ends — don't wait on transcription.
        await resumeMediaIfNeeded()

        let shownElapsed = await MainActor.run {
            appState.playSound("Pop")
            return appState.meter.elapsed
        }
        // What the indicator's timer showed at the end, next to the real
        // length: a timer that does not follow the source shows 0 here.
        Log.pipeline.notice("Recorded \(duration, format: .fixed(precision: 1), privacy: .public)s from \(inputSource, privacy: .public); the indicator showed \(shownElapsed, format: .fixed(precision: 1), privacy: .public)s")

        guard duration >= Constants.Audio.minRecordingDuration else {
            dropTargetContext()
            await MainActor.run {
                appState.pipelineState = .idle
                appState.meter.reset()
            }
            return
        }

        // Handed over now: the next dictation may replace the actor's task
        // before this one reaches refinement.
        let targetContext = targetContextTask
        let correctionTarget = correctionTarget
        let dictation = dictationCount
        targetContextTask = nil
        self.correctionTarget = nil
        // Nothing cancels this task: a finished recording always goes on to
        // insertion and History.
        Task {
            await processCapturedAudio(
                pcmData: pcmData,
                duration: duration,
                recordedAt: recordedAt,
                inputSource: inputSource,
                targetContext: targetContext,
                correctionTarget: correctionTarget,
                dictation: dictation
            )
        }
    }

    /// Peak and RMS of a buffer of 32-bit float samples.
    private static func amplitude(of pcmData: Data) -> (peak: Float, rms: Float) {
        let count = pcmData.count / MemoryLayout<Float>.size
        guard count > 0 else { return (0, 0) }
        return pcmData.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Float.self)
            var peak: Float = 0
            var sumOfSquares: Float = 0
            for i in 0..<count {
                let sample = abs(samples[i])
                if sample > peak { peak = sample }
                sumOfSquares += samples[i] * samples[i]
            }
            return (peak, (sumOfSquares / Float(count)).squareRoot())
        }
    }

    /// Ends the context read of a dictation that will not be processed.
    /// The reader may be polling a cold browser for seconds.
    private func dropTargetContext() {
        targetContextTask?.cancel()
        targetContextTask = nil
        correctionTarget = nil
    }

    /// Resume system media iff we paused it for this dictation. Idempotent, and
    /// a no-op when this dictation paused nothing.
    private func resumeMediaIfNeeded() async {
        await mediaController.resumeAfterDictation()
    }

    private func processCapturedAudio(
        pcmData: Data,
        duration: TimeInterval,
        recordedAt: Date,
        inputSource: String,
        targetContext: Task<TargetContext, Never>?,
        correctionTarget: CorrectionWatcher.Target?,
        dictation: Int
    ) async {
        // Capture diagnostics. A near-zero peak means the source handed over
        // silence, which separates a dead microphone from a bad transcription -
        // the two look identical from the text alone.
        let (peak, rms) = Self.amplitude(of: pcmData)
        Log.audio.notice("Captured \(pcmData.count, privacy: .public) bytes, \(duration, privacy: .public)s, peak \(peak, privacy: .public), rms \(rms, privacy: .public)")
        // Digital silence: the source is delivering no signal at all, as a
        // MacBook microphone does with the lid closed, or a meeting app's
        // loopback device while no call runs. A live microphone never gets
        // this low, even in a silent room. Transcribing it would find no text
        // and end quietly, which looks as if Dictify heard and dropped the
        // words, so say what happened instead.
        if peak < Constants.Audio.digitalSilencePeak {
            Log.audio.error("Capture is digital silence - the \(inputSource, privacy: .public) delivered no signal")
            targetContext?.cancel()
            let message = inputSource == "voicestick" ? "No sound from VoiceStick" : "No sound from the mic"
            await MainActor.run {
                appState.pipelineState = .error(message)
                appState.meter.reset()
                appState.playSound("Basso")
            }
            return
        }
        if peak < 0.001 {
            Log.audio.error("Capture is near silent - the source produced almost no signal")
        }

        let processingStart = ContinuousClock.now
        let audio = CapturedAudio(pcmData: pcmData)
        let dictationID = UUID()
        let (primaryProvider, collectTrainingData) = await MainActor.run {
            (settings.transcriptionProvider, settings.trainingDataCollectionEnabled)
        }
        // Training mode transcribes the audio with every other model too, so
        // each sample holds what all of them heard.
        let transcriber = transcriber
        let otherProviders = collectTrainingData
            ? TranscriptionProvider.allCases.filter { $0 != primaryProvider && transcriber.isAvailable($0) }
            : []
        // Nil unless the user turned training data collection on.
        let recorder = collectTrainingData ? trainingRecorder : nil
        if let recorder {
            Task.detached(priority: .utility) {
                await recorder.saveRecording(
                    id: dictationID,
                    audio: audio,
                    recordedAt: recordedAt,
                    peak: peak,
                    rms: rms,
                    inputSource: inputSource,
                    primaryProvider: primaryProvider
                )
            }
        }

        // Start the 100ms focus-handoff wait NOW, concurrent with upload +
        // refine. By the time we're ready to insert, it's already elapsed.
        let focusHandoffTask = Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        await MainActor.run {
            appState.pipelineState = .transcribing
        }

        let signpostID = Log.pipelineSignpost.makeSignpostID()
        let state = Log.pipelineSignpost.beginInterval("upload", id: signpostID)

        // Snippet cues ride along with the dictionary terms so Whisper
        // transcribes them as written — an invented cue like "pasteclip"
        // otherwise splits into "paste clip" and is harder to match. Local
        // models take no prompt; the dictionary still reaches refinement.
        let dictPrompt = await MainActor.run {
            let parts = [dictionaryStore.promptString] + snippetStore.cueTerms
            return parts.filter { !$0.isEmpty }.joined(separator: ", ")
        }

        let transcriptText: String
        let primaryStart = ContinuousClock.now
        do {
            let primary = try await transcriber.transcribe(audio, with: primaryProvider, dictionaryPrompt: dictPrompt)
            transcriptText = primary.text
            Log.pipelineSignpost.endInterval("upload", state)
            Log.pipeline.notice("Transcribed with \(primaryProvider.rawValue, privacy: .public) in \(Int(primary.latency * 1000), privacy: .public)ms (model load \(Int(primary.modelLoadTime * 1000), privacy: .public)ms)")
            if let recorder {
                let record = Self.transcriptRecord(primary, role: .primary, prompt: dictPrompt)
                Task.detached(priority: .utility) { await recorder.saveTranscript(id: dictationID, record) }
            }
            startOtherTranscriptions(otherProviders, audio: audio, prompt: dictPrompt, dictationID: dictationID, recorder: recorder)
        } catch {
            Log.pipelineSignpost.endInterval("upload", state)
            if !Self.isCancellation(error) {
                // A failed or silent main transcription is still worth
                // keeping: the audio and the other models' output remain.
                if let recorder {
                    let record = Self.failedTranscriptRecord(
                        primaryProvider, role: .primary, error: error,
                        latency: SpeechTranscriber.seconds(since: primaryStart), prompt: dictPrompt
                    )
                    Task.detached(priority: .utility) {
                        await recorder.saveTranscript(id: dictationID, record)
                        await recorder.saveRefinement(id: dictationID, Self.unrefinedRecord(.notReached, input: nil, finalText: nil))
                    }
                }
                startOtherTranscriptions(otherProviders, audio: audio, prompt: dictPrompt, dictationID: dictationID, recorder: recorder)
            }
            await handleTranscriptionFailure(error)
            return
        }

        // Misheard forms the user corrected before, and that are not real
        // words, are fixed before anything else sees the transcript.
        let rawTranscript = await MainActor.run { dictionaryStore.applyLearnedReplacements(to: transcriptText) }

        // In History before anything else can go wrong: whatever happens to
        // refinement, insertion or the app itself, the words are kept. The
        // entry gets its final text once that has been inserted.
        await MainActor.run {
            historyStore.add(TranscriptionRecord(
                id: dictationID,
                rawText: transcriptText,
                refinedText: rawTranscript,
                durationSeconds: duration,
                provider: primaryProvider
            ))
        }

        // Read in the background since recording started. Normally done by
        // now; if a cold browser is still building its page tree, cancelling
        // ends that wait with what was read so far, so context never delays
        // the dictation.
        targetContext?.cancel()
        let target = await targetContext?.value

        var finalText = rawTranscript
        var refinementSucceeded = false
        // What refinement got and returned, kept only for training data.
        var refinementRecord: RefinementRecord?

        let refinementEnabled = await MainActor.run { settings.refinementEnabled }
        let hasSnippets = await MainActor.run { !snippetStore.snippets.isEmpty }
        // Skip refinement entirely for short clean utterances — cuts ~200-800ms
        // off quick commands like "yes", "next slide", "ok sounds good". With
        // snippets, stay on the refinement path only when a cue plausibly
        // appears in the transcript: short junk transcripts (Whisper
        // hallucinating on silence/noise) otherwise reach GPT-OSS with nothing
        // to clean, and it can parrot a few-shot exemplar into the output. The
        // local matcher already catches split/reformatted cues ("paste clip"),
        // so only a badly misheard cue inside a ≤6-word utterance loses model
        // expansion — far cheaper than inserting hallucinated text.
        var skipRefinement = Self.shouldSkipRefinement(rawTranscript: rawTranscript)
        if skipRefinement && hasSnippets {
            let cuePresent = await MainActor.run { snippetStore.containsCue(in: rawTranscript) }
            skipRefinement = !cuePresent
        }
        if recorder != nil && !(refinementEnabled && !skipRefinement) {
            refinementRecord = Self.unrefinedRecord(refinementEnabled ? .skippedShortUtterance : .disabled, input: rawTranscript, finalText: nil)
        }
        if refinementEnabled && !skipRefinement {
            await MainActor.run {
                appState.pipelineState = .refining
            }

            let refineState = Log.pipelineSignpost.beginInterval("refine", id: signpostID)
            let dictContext = await MainActor.run { dictionaryStore.refinementContext }
            // Built on the main actor: resolves {{date}}/{{time}}/{{clipboard}}
            // before the prompt is sent. Empty string when no snippets exist.
            let snippetCtx = await MainActor.run { snippetStore.snippetContext() }
            let speedMode = await MainActor.run { settings.refinementSpeedMode }
            let model = Self.resolveGPTOssModel(from: speedMode)
            let effort = Self.resolveReasoningEffort(from: speedMode)
            let refineStart = ContinuousClock.now
            if recorder != nil {
                refinementRecord = await MainActor.run {
                    RefinementRecord(
                        schemaVersion: TrainingDataFormat.schemaVersion,
                        status: .failed,
                        modelName: model,
                        modelVersion: nil,
                        reasoningEffort: effort,
                        instructions: [],
                        dictionary: dictionaryStore.entries.map {
                            RefinementRecord.DictionaryTerm(term: $0.term, heardAs: $0.heardAs.map(\.text))
                        },
                        snippets: snippetStore.snippets.map { RefinementRecord.SnippetUsed(cue: $0.cue, body: $0.body) },
                        input: rawTranscript,
                        output: nil,
                        finalText: nil,
                        latencyMs: nil,
                        error: nil
                    )
                }
            }
            do {
                // The output guard compares against the transcript both as
                // spoken and with matched cues expanded, since the model may or
                // may not expand a cue. Clipboard stays a literal placeholder,
                // matching what the model sees.
                let snippetExpanded: String? = hasSnippets
                    ? await MainActor.run { snippetStore.expandCues(in: rawTranscript, resolvingClipboard: false) }
                    : nil
                let dictionaryTerms = await MainActor.run { dictionaryStore.entries.map(\.term) }
                #if DEBUG
                // Holds the refining stage open for E2E runs, which must act
                // inside it: -debugRefinementDelay '<real>4</real>'.
                if let delay = UserDefaults.standard.object(forKey: "debugRefinementDelay") as? Double {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                #endif
                let output = try await gptOssService.refine(
                    rawTranscript: rawTranscript,
                    dictionaryContext: dictContext,
                    snippetContext: snippetCtx,
                    target: target,
                    model: model,
                    reasoningEffort: effort,
                    snippetExpandedTranscript: snippetExpanded,
                    dictionaryTerms: dictionaryTerms
                )
                finalText = output.text
                refinementSucceeded = true
                refinementRecord?.status = output.guardRejection == nil ? .refined : .guardRejected
                refinementRecord?.modelName = output.model
                refinementRecord?.modelVersion = output.systemFingerprint
                refinementRecord?.instructions = output.messages
                refinementRecord?.output = output.modelOutput
                refinementRecord?.error = output.guardRejection.map { "Output guard: \($0)" }
                refinementRecord?.latencyMs = Self.milliseconds(since: refineStart)
            } catch {
                Log.pipeline.notice("Refinement failed, using raw transcript: \(error.localizedDescription, privacy: .public)")
                finalText = rawTranscript
                if refinementRecord != nil {
                    refinementRecord?.status = .failed
                    refinementRecord?.error = error.localizedDescription
                    refinementRecord?.latencyMs = Self.milliseconds(since: refineStart)
                    refinementRecord?.instructions = GPTOssService.instructions(
                        rawTranscript: rawTranscript,
                        dictionaryContext: dictContext,
                        snippetContext: snippetCtx,
                        target: target
                    )
                }
            }
            Log.pipelineSignpost.endInterval("refine", refineState)
        }

        // Snippet expansion: the refinement model handles misheard/reformatted
        // cues (SnippetStore.snippetContext / GPTOssService); this deterministic
        // pass catches cues the model left literal — small models skip them —
        // and covers the refinement-disabled/failed paths. After successful
        // refinement the text may already contain spliced bodies, so cues that
        // also occur inside a snippet body are skipped there — expanding them
        // again would duplicate the body.
        if hasSnippets {
            let textToExpand = finalText
            let skipEmbedded = refinementSucceeded
            finalText = await MainActor.run {
                snippetStore.expandCues(in: textToExpand, skippingCuesEmbeddedInBodies: skipEmbedded)
            }
        }

        // Refinement can reintroduce a learned misheard form, or produce one
        // from a transcript that did not contain it.
        let textToCorrect = finalText
        finalText = await MainActor.run { dictionaryStore.applyLearnedReplacements(to: textToCorrect) }

        // The refinement prompt carries {{clipboard}} as a literal placeholder —
        // clipboard contents never leave the Mac — so resolve whatever the model
        // (or a body spliced above) left behind, locally, right before insertion.
        if finalText.contains("{{clipboard}}") {
            let textToResolve = finalText
            finalText = await MainActor.run {
                let clipboard = NSPasteboard.general.string(forType: .string) ?? ""
                return textToResolve.replacingOccurrences(of: "{{clipboard}}", with: clipboard)
            }
        }

        await MainActor.run {
            appState.pipelineState = .inserting
        }

        let insertState = Log.pipelineSignpost.beginInterval("insert", id: signpostID)
        // Wait for the 100ms focus-handoff window we kicked off at the start of
        // processing; by now it has almost certainly already elapsed.
        _ = await focusHandoffTask.value
        // Fit the text to the words around the cursor as it is now: the user
        // may have moved to another field or spot while Dictify transcribed.
        // When the field cannot be read now, the text goes in as it is.
        // History keeps it without the joining spaces.
        var insertion = finalText
        if let snapshot = target?.field, let current = await TargetContextReader.currentField() {
            insertion = current.fitted(finalText, refinedFor: snapshot.join)
        }
        finalText = insertion.trimmingCharacters(in: .whitespaces)
        let outcome = await insertText(insertion)
        Log.pipelineSignpost.endInterval("insert", insertState)
        if outcome != .notInserted, let correctionTarget {
            startCorrectionWatch(correctionTarget, inserted: insertion, dictation: dictation)
        }

        let transcribedText = finalText
        if let recorder, var refinementRecord {
            refinementRecord.finalText = transcribedText
            refinementRecord.totalLatencyMs = Self.milliseconds(since: processingStart)
            Task.detached(priority: .utility) { await recorder.saveRefinement(id: dictationID, refinementRecord) }
        }
        await MainActor.run {
            historyStore.finish(dictationID, refinedText: transcribedText)
            statsStore.record(text: transcribedText, durationSeconds: duration)
            dictionaryStore.recordUse(in: transcribedText)
        }

        await MainActor.run {
            appState.pipelineState = .idle
            appState.meter.reset()
            appState.playSound("Glass")
            if outcome == .parkedUnconfirmed {
                Self.announceParkedDictation(unconfirmed: true)
            }
        }
    }

    private enum InsertOutcome {
        case inserted
        /// Taken by a field that cannot confirm it, and parked on the
        /// clipboard as well. See `AccessibilityInserter.InsertionResult`.
        case parkedUnconfirmed
        case notInserted
    }

    /// Discards the recording that a tap on the activation key started. A tap
    /// while an earlier dictation is transcribed or refined started none, and
    /// must leave that dictation and its state alone.
    func cancelRecording() async {
        startGeneration &+= 1
        guard recordingIsOpen else {
            Log.pipeline.notice("Tap ignored: it started no recording")
            return
        }
        recordingIsOpen = false
        cancelMaxDurationStop()
        dropTargetContext()
        activeSource.stopCapture()
        await stopElapsedTimer()
        await resumeMediaIfNeeded()
        await MainActor.run {
            appState.pipelineState = .idle
            appState.meter.reset()
        }
    }

    /// Invoked by AudioEngine when the capture is forcibly terminated
    /// (device change, system sleep, buffer overflow, converter error).
    private func handleInterruption(_ reason: AudioEngineInterruption) async {
        startGeneration &+= 1
        recordingIsOpen = false
        Log.pipeline.notice("Audio capture interrupted: \(String(describing: reason), privacy: .public)")
        // The words spoken before the microphone went off are as good as any
        // others: end the dictation there, as if the key had been let go.
        if reason == .microphoneOff, activeSource.recordingDuration >= Constants.Audio.minRecordingDuration {
            await finishRecording()
            return
        }
        cancelMaxDurationStop()
        dropTargetContext()
        activeSource.stopCapture()
        await stopElapsedTimer()
        await resumeMediaIfNeeded()
        let message = reason.userMessage
        await MainActor.run {
            appState.pipelineState = .error(message)
            appState.meter.reset()
            appState.playSound("Basso")
        }
    }

    private func scheduleMaxDurationStop() {
        maxRecordingTask?.cancel()
        maxRecordingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Constants.Audio.maxRecordingDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.stopRecording()
        }
    }

    private func cancelMaxDurationStop() {
        maxRecordingTask?.cancel()
        maxRecordingTask = nil
    }

    /// Shows the running time of the source this dictation records from. The
    /// cap countdown is read from the same value.
    private func startElapsedTimer() async {
        let source = activeSource
        let state = appState
        await MainActor.run {
            elapsedTimer.start {
                state.meter.elapsed = source.recordingDuration
            }
        }
    }

    private func stopElapsedTimer() async {
        await MainActor.run {
            elapsedTimer.stop()
        }
    }

    /// Watches the field for the user's corrections in the background and
    /// adds the accepted ones to the dictionary.
    private func startCorrectionWatch(_ target: CorrectionWatcher.Target, inserted: String, dictation: Int) {
        guard dictation == dictationCount else {
            Log.pipeline.notice("Correction watch skipped: a newer dictation has started")
            return
        }
        correctionWatchTask?.cancel()
        let store = dictionaryStore
        correctionWatchTask = Task.detached {
            let corrections = await CorrectionWatcher.watch(target, inserted: inserted)
            guard !corrections.isEmpty else { return }
            await MainActor.run {
                var learned = 0
                var awaitingRepeat = 0
                var autoReplace = 0
                for correction in corrections {
                    switch CorrectionLearner.assess(correction) {
                    case .reject:
                        continue
                    case .learn(let replace):
                        guard store.learn(term: correction.corrected, heard: correction.heard, autoReplace: replace) else { continue }
                        learned += 1
                        if replace { autoReplace += 1 }
                    case .confirmFirst(let replace):
                        if store.learnWhenConfirmed(term: correction.corrected, heard: correction.heard, autoReplace: replace) {
                            learned += 1
                            if replace { autoReplace += 1 }
                        } else {
                            awaitingRepeat += 1
                        }
                    }
                }
                Log.pipeline.notice("Learned \(learned, privacy: .public) of \(corrections.count, privacy: .public) correction(s), \(autoReplace, privacy: .public) auto-replacing, \(awaitingRepeat, privacy: .public) awaiting a repeat")
            }
        }
    }

    private func insertText(_ text: String) async -> InsertOutcome {
        // Focus-handoff wait is now overlapped with upload + refine in
        // `processCapturedAudio`, so by the time we reach here the target app
        // has regained focus. No fresh sleep needed.

        let insertionResult = await accessibilityInserter.insert(text)

        if insertionResult.inserted {
            if insertionResult.unconfirmed {
                // The element took the text but shows nothing to confirm it.
                // A ⌘V on top could insert it twice, so park it without one:
                // if it went in, nothing is lost; if not, ⌘V has it.
                let parked = await MainActor.run { PasteboardStash.shared.park(text) }
                return parked ? .parkedUnconfirmed : .inserted
            }
            await MainActor.run {
                AccessibilityInserter.announceInsertionSuccess()
            }
            return .inserted
        }

        // Fallback to clipboard paste — works with Electron apps (WhatsApp, Slack, etc.)
        let paster = clipboardPaster
        let diagnostics = insertionResult.diagnostics
        let pasteOutcome: ClipboardPasteOutcome = await MainActor.run {
            // The paste may still go nowhere - a file list or a canvas has
            // focus, the host drops the keystroke. That verdict only arrives
            // about 1.5 seconds from now, after this dictation has finished, so
            // the text is parked from there.
            paster.paste(text, diagnostics: diagnostics) {
                Self.announceParkedDictation()
            }
        }

        switch pasteOutcome {
        case .success:
            await MainActor.run {
                AccessibilityInserter.announceInsertionSuccess()
            }
            return .inserted
        case .skippedSecureField, .postEventDenied:
            // Nothing was pasted and nothing will be. Park the dictation so
            // ⌘V still has it, and say why it has to be by hand.
            await MainActor.run {
                let parked = PasteboardStash.shared.park(text)
                Self.presentInsertionFailureAlert(outcome: pasteOutcome, parked: parked)
            }
            return .notInserted
        }
    }

    /// A parked dictation is silent: no message in the indicator and no error
    /// sound. It simply waits on the clipboard, so ⌘V pastes it (the user
    /// asked for no alert, 2026-12-07). Only VoiceOver users hear about it,
    /// since they cannot see that nothing was inserted.
    ///
    /// `unconfirmed`: the text may have gone in - the field could not say.
    @MainActor
    private static func announceParkedDictation(unconfirmed: Bool = false) {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: unconfirmed
                    ? "Dictation may not have been inserted. Press Command V to paste it."
                    : "Dictation not inserted. Press Command V to paste it.",
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }

    /// The insertion failure alert on screen, if any. One is enough: a second
    /// failure behind it says the same thing, and the newer dictation is the
    /// one on the clipboard.
    @MainActor private static var insertionFailureAlert: NSAlert?

    /// Closes the alert when its button is clicked. Buttons hold their target
    /// weakly, so this one lives for the life of the app.
    @MainActor private final class InsertionAlertCloser: NSObject {
        static let shared = InsertionAlertCloser()

        @objc func close(_ sender: NSButton) {
            sender.window?.orderOut(nil)
            TranscriptionPipeline.insertionFailureAlert = nil
        }
    }

    /// Shows the alert without a modal session. `runModal()` held the main
    /// thread until the alert was closed: no hotkey event was delivered, the
    /// dictation was not saved to history and the pipeline stayed in
    /// `.inserting`, so every new dictation was ignored. The window floats
    /// above other apps without taking the focus from the one in front.
    @MainActor
    private static func presentInsertionFailureAlert(outcome: ClipboardPasteOutcome, parked: Bool) {
        guard insertionFailureAlert == nil else {
            Log.ui.notice("Insertion failure alert already on screen - not shown again")
            return
        }
        let minutes = Int(Constants.Clipboard.parkDuration / 60)
        let onClipboard = parked
            ? " It is on the clipboard for the next \(minutes) minutes - press ⌘V where you want it."
            : " It is in Dictify's history."
        let alert = NSAlert()
        switch outcome {
        case .skippedSecureField:
            alert.messageText = "Dictation not inserted"
            alert.informativeText = "Dictify never pastes into a password or secure field." + onClipboard
        case .postEventDenied:
            alert.messageText = "Dictation not inserted"
            alert.informativeText = "macOS blocked the paste keystroke." + onClipboard
        case .success:
            return
        }
        alert.alertStyle = .warning
        let ok = alert.addButton(withTitle: "OK")
        ok.target = InsertionAlertCloser.shared
        ok.action = #selector(InsertionAlertCloser.close(_:))
        alert.layout()
        let window = alert.window
        window.level = .floating
        window.center()
        insertionFailureAlert = alert
        window.orderFrontRegardless()
        Log.ui.notice("Insertion failure alert shown")
    }

    /// Maps the user-facing speed mode to the Groq model name.
    private static func resolveGPTOssModel(from mode: String) -> String {
        switch mode {
        case "fast": return Constants.API.gptOssModelFast
        default: return Constants.API.gptOssModelQuality
        }
    }

    /// Fast prioritizes speed, so use shallower reasoning; Quality keeps medium.
    private static func resolveReasoningEffort(from mode: String) -> String {
        mode == "fast" ? "low" : "medium"
    }

    /// Refinement is only useful when there are fillers, self-corrections, or
    /// long sentences to punctuate. For tiny commands the speech model's raw
    /// output is already fine — skipping saves the entire GPT-OSS round-trip.
    ///
    /// Words are compared, not substrings: Parakeet keeps fillers and puts
    /// them anywhere, with punctuation attached ("Um, so", "what was that
    /// about uh"), while "umbrella" or "periodically" hold no filler or
    /// command at all.
    private static func shouldSkipRefinement(rawTranscript: String) -> Bool {
        guard rawTranscript.split(whereSeparator: \.isWhitespace).count <= 6 else { return false }
        let words = rawTranscript.lowercased()
            .split { !$0.isLetter && $0 != "'" && $0 != "\u{2019}" }
            .map(String.init)

        let fillerWords: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "hmm", "like"]
        if words.contains(where: fillerWords.contains) { return false }

        // Multi-word fillers, and dictation commands GPT-OSS converts to symbols.
        let phrases: [[String]] = [
            ["you", "know"], ["i", "mean"], ["kind", "of"], ["sort", "of"],
            ["comma"], ["period"], ["question", "mark"], ["exclamation", "point"],
            ["new", "line"], ["new", "paragraph"]
        ]
        let hasPhrase = phrases.contains { phrase in
            words.indices.contains { words[$0...].starts(with: phrase) }
        }
        return !hasPhrase
    }

    // MARK: - Providers and training data

    /// Training mode: transcribes the same audio with each other model, one
    /// after the other, at background priority. Starts only once the main
    /// transcription is done, so the main model never shares the Neural
    /// Engine or the network with them. Results go to the training data
    /// only. Never changes what is inserted.
    private func startOtherTranscriptions(
        _ providers: [TranscriptionProvider],
        audio: CapturedAudio,
        prompt: String,
        dictationID: UUID,
        recorder: TrainingDataRecorder?
    ) {
        guard !providers.isEmpty, let recorder else { return }
        let transcriber = transcriber
        Task.detached(priority: .utility) {
            for provider in providers {
                let start = ContinuousClock.now
                let record: ProviderTranscriptRecord
                do {
                    let result = try await transcriber.transcribe(audio, with: provider, dictionaryPrompt: prompt)
                    record = Self.transcriptRecord(result, role: .background, prompt: prompt)
                } catch {
                    record = Self.failedTranscriptRecord(
                        provider, role: .background, error: error,
                        latency: SpeechTranscriber.seconds(since: start), prompt: prompt
                    )
                }
                Log.pipeline.notice("Training transcription \(provider.rawValue, privacy: .public): \(record.text == nil ? "failed" : "done", privacy: .public) in \(record.latencyMs, privacy: .public)ms")
                await recorder.saveTranscript(id: dictationID, record)
            }
        }
    }

    private static func transcriptRecord(
        _ result: ProviderTranscript,
        role: ProviderTranscriptRecord.Role,
        prompt: String
    ) -> ProviderTranscriptRecord {
        ProviderTranscriptRecord(
            schemaVersion: TrainingDataFormat.schemaVersion,
            provider: result.provider.rawValue,
            role: role,
            modelName: result.provider.modelName,
            modelVersion: result.provider.modelVersion,
            text: result.text,
            error: nil,
            latencyMs: Int((result.latency * 1000).rounded()),
            modelLoadMs: Int((result.modelLoadTime * 1000).rounded()),
            confidence: result.confidence,
            prompt: result.provider.isLocal || prompt.isEmpty ? nil : prompt,
            completedAt: Date()
        )
    }

    private static func failedTranscriptRecord(
        _ provider: TranscriptionProvider,
        role: ProviderTranscriptRecord.Role,
        error: Error,
        latency: TimeInterval,
        prompt: String
    ) -> ProviderTranscriptRecord {
        let message: String
        if case APIError.emptyTranscription = error {
            message = "No speech detected"
        } else {
            message = error.localizedDescription
        }
        return ProviderTranscriptRecord(
            schemaVersion: TrainingDataFormat.schemaVersion,
            provider: provider.rawValue,
            role: role,
            modelName: provider.modelName,
            modelVersion: provider.modelVersion,
            text: nil,
            error: message,
            latencyMs: Int((latency * 1000).rounded()),
            modelLoadMs: 0,
            confidence: nil,
            prompt: provider.isLocal || prompt.isEmpty ? nil : prompt,
            completedAt: Date()
        )
    }

    /// A refinement record for a dictation that made no refinement request.
    private static func unrefinedRecord(
        _ status: RefinementRecord.Status,
        input: String?,
        finalText: String?
    ) -> RefinementRecord {
        RefinementRecord(
            schemaVersion: TrainingDataFormat.schemaVersion,
            status: status,
            modelName: nil,
            modelVersion: nil,
            reasoningEffort: nil,
            instructions: [],
            dictionary: [],
            snippets: [],
            input: input,
            output: nil,
            finalText: finalText,
            latencyMs: nil,
            error: nil
        )
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((SpeechTranscriber.seconds(since: start) * 1000).rounded())
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case APIError.cancelled = error { return true }
        return false
    }

    /// The main transcription produced no text. Silence and cancellation go
    /// quietly back to idle; anything else is shown as an error.
    private func handleTranscriptionFailure(_ error: Error) async {
        if case APIError.emptyTranscription = error {
            Log.pipeline.notice("Transcription found no words - nothing to insert")
            await returnToIdle()
            return
        }
        if Self.isCancellation(error) {
            Log.pipeline.notice("Transcription cancelled by user")
            await returnToIdle()
            return
        }
        await handleError(error)
    }

    private func returnToIdle() async {
        await MainActor.run {
            appState.pipelineState = .idle
            appState.meter.reset()
        }
    }

    private func handleError(_ error: Error) async {
        // Cancellation is benign — don't surface as a user-visible error.
        if case APIError.cancelled = error {
            Log.pipeline.notice("Request cancelled — returning to idle")
            await MainActor.run {
                appState.pipelineState = .idle
                appState.meter.reset()
            }
            return
        }

        let message: String
        if let apiError = error as? APIError {
            message = apiError.localizedDescription
        } else {
            message = error.localizedDescription
        }
        Log.pipeline.error("Pipeline error: \(message, privacy: .public)")

        await MainActor.run {
            appState.pipelineState = .error(message)
            appState.meter.reset()
            appState.playSound("Basso")
        }
    }
}
