@preconcurrency import AVFoundation
import Accelerate
import AppKit
import CoreAudio
import IOKit
import os

/// A selectable audio input (microphone) device.
struct AudioInputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    /// `kAudioDeviceTransportType*`: built-in, USB, Bluetooth, virtual, ...
    let transport: UInt32
    /// The Mac's own microphone. A headset in the headphone jack has the
    /// built-in transport too, but it works with the lid closed.
    let isBuiltIn: Bool
}

/// The microphone a dictation records from, as `AudioDeviceManager.resolveInput`
/// decides it.
enum InputDeviceResolution: Equatable {
    /// Record from this device. `replacesClosedBuiltIn` is true when System
    /// Default is the built-in microphone, which is off with the lid closed,
    /// and this device stands in for it.
    case device(AudioInputDevice, replacesClosedBuiltIn: Bool)
    /// The lid is closed, and the built-in microphone is the one the user chose
    /// or the only one there is.
    case builtInOffLidClosed
    /// No input device exists at all.
    case none
}

/// Whether the MacBook lid is closed (clamshell mode).
///
/// With the lid closed the built-in microphone is cut off in hardware: it stays
/// listed, and often stays the macOS default input, but every sample it
/// delivers is zero. Macs without a lid have no clamshell state and read open.
enum Lid {
    static var isClosed: Bool {
        #if DEBUG
        // Lets the E2E harness (scripts/verify-silent-microphone.sh) simulate
        // clamshell mode, which a script cannot cause. A launch argument:
        // -debugLidClosed '<true/>'.
        if let simulated = UserDefaults.standard.object(forKey: "debugLidClosed") as? Bool {
            return simulated
        }
        #endif
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(rootDomain) }
        let state = IORegistryEntryCreateCFProperty(
            rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue()
        return (state as? Bool) ?? false
    }
}

/// Thin Core Audio wrapper for enumerating input devices and resolving the
/// user's stored device UID to a live `AudioDeviceID`. UIDs are stable across
/// reconnects/reboots; raw `AudioDeviceID`s are not, so we persist the UID.
enum AudioDeviceManager {
    /// All currently-connected devices that expose at least one input channel.
    static func inputDevices() -> [AudioInputDevice] {
        allDeviceIDs().compactMap { id in
            guard inputChannelCount(of: id) > 0,
                  let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, selector: kAudioObjectPropertyName),
                  // Core Audio's own wrapper around the default device, which
                  // appears while an app is recording. Not a microphone anyone
                  // can choose: it is gone with the recording.
                  !uid.hasPrefix("CADefaultDeviceAggregate")
            else { return nil }
            let transport = transportType(of: id)
            return AudioInputDevice(
                id: id, uid: uid, name: name, transport: transport,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn && inputDataSource(of: id) == internalMicrophone
                    || isSimulatedBuiltIn(uid)
            )
        }
    }

    /// Lets the E2E harness (scripts/verify-silent-microphone.sh) use a test
    /// microphone as the MacBook one, so that it can hear a voice whatever the
    /// real lid does. A launch argument: -debugBuiltInMicrophoneUID <uid>.
    private static func isSimulatedBuiltIn(_ uid: String) -> Bool {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "debugBuiltInMicrophoneUID") == uid
        #else
        return false
        #endif
    }

    /// The microphone to record from for the stored choice (`preferredUID`,
    /// empty for System Default): the chosen device while it is connected,
    /// otherwise the macOS default input.
    ///
    /// A connected microphone chosen by name is never swapped for another one:
    /// recording from a microphone the user did not pick would defeat the
    /// choice. With the lid closed the built-in microphone delivers only
    /// silence, so when it is the chosen one there is nothing to record from.
    ///
    /// System Default names no microphone. When it leads to the built-in one
    /// with the lid closed, another real microphone stands in: the first wired,
    /// Bluetooth or display microphone (a dock's, a headset's).
    ///
    /// Some devices never stand in. Virtual and aggregate devices are software
    /// that usually has no sound of its own (a meeting app's loopback). An
    /// iPhone (Continuity) microphone takes 3-5 s to come up, so the start of
    /// the dictation would be lost, and the phone may be in a pocket. Each can
    /// still be chosen by name.
    static func resolveInput(preferredUID: String, lidClosed: Bool = Lid.isClosed) -> InputDeviceResolution {
        let devices = inputDevices()
        let defaultID = defaultInputDeviceID()
        if let chosen = devices.first(where: { !preferredUID.isEmpty && $0.uid == preferredUID }) {
            return lidClosed && chosen.isBuiltIn
                ? .builtInOffLidClosed
                : .device(chosen, replacesClosedBuiltIn: false)
        }
        guard let systemDefault = devices.first(where: { $0.id == defaultID }) else { return .none }
        guard lidClosed, systemDefault.isBuiltIn else {
            return .device(systemDefault, replacesClosedBuiltIn: false)
        }
        if let standIn = devices.first(where: canStandIn) {
            return .device(standIn, replacesClosedBuiltIn: true)
        }
        return .builtInOffLidClosed
    }

    private static func canStandIn(_ device: AudioInputDevice) -> Bool {
        guard !device.isBuiltIn else { return false }
        switch device.transport {
        case kAudioDeviceTransportTypeVirtual,
             kAudioDeviceTransportTypeAggregate,
             kAudioDeviceTransportTypeAutoAggregate,
             kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless:
            return false
        default:
            return true
        }
    }

    /// Device macOS currently uses as the default input — i.e. what
    /// "System Default" actually routes to right now.
    static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceID
        ) == noErr, deviceID != 0 else { return nil }
        return deviceID
    }

    /// Name of the current default input device (e.g. "MacBook Pro Microphone").
    static func defaultInputDeviceName() -> String? {
        guard let deviceID = defaultInputDeviceID() else { return nil }
        return stringProperty(deviceID, selector: kAudioObjectPropertyName)
    }

    // MARK: - Core Audio plumbing

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        ) == noErr else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        guard count > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids
        ) == noErr else { return [] }
        return ids
    }

    private static func transportType(of device: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &dataSize, &transport) == noErr else {
            return kAudioDeviceTransportTypeUnknown
        }
        return transport
    }

    /// 'imic', the data source of the Mac's own microphone. The headphone jack
    /// has another one.
    private static let internalMicrophone: UInt32 = 0x696D_6963

    private static func inputDataSource(of device: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var source: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &dataSize, &source) == noErr else { return nil }
        return source
    }

    private static func inputChannelCount(of device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return 0 }

        let bufferList = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { bufferList.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &dataSize, bufferList) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(
            bufferList.assumingMemoryBound(to: AudioBufferList.self)
        )
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ device: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString? = nil
        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(device, &address, 0, nil, &dataSize, $0)
        }
        guard status == noErr else { return nil }
        return value as String?
    }
}

/// Reason why an in-flight recording was forcibly terminated.
///
/// The pipeline surfaces these to the user as recoverable errors — none are crashes.
enum AudioEngineInterruption: Sendable, Equatable {
    case deviceChanged
    /// The microphone went off during the recording, and no other one may take
    /// its place. What it recorded before that is good and is still there for
    /// `stopCapture` to return.
    case microphoneOff
    case systemSleep
    case bufferOverflow
    case conversionFailed(String)

    var userMessage: String {
        switch self {
        case .deviceChanged: return "Audio device changed. Please try again."
        case .microphoneOff: return "No sound from the mic"
        case .systemSleep: return "Recording interrupted by sleep."
        case .bufferOverflow: return "Recording too long — please try again."
        case .conversionFailed: return "Audio conversion failed. Please try again."
        }
    }
}

final class AudioEngine: @unchecked Sendable {
    // Serial queue guarding *all* mutable state below. Never block the audio
    // thread on it for long — only short `sync` appends + state reads.
    private let stateQueue = DispatchQueue(label: "com.dictify.audioengine.state")

    /// Every change to the engine and its tap happens on this queue, so that a
    /// stop, a start and a recovery take turns. Whoever starts something checks
    /// `captureGeneration` here first, and whoever stops something raises it
    /// before coming here: nothing can then be started again after a stop.
    /// Never enter it with `stateQueue` held.
    private let hardwareQueue = DispatchQueue(label: "com.dictify.audioengine.hardware")

    // Recreated during start retries: once an input route goes bad, the engine's
    // inputNode can hold a stale hardware format that `reset()` does not flush,
    // and every subsequent start fails with -10868 until the instance is replaced.
    private var engine = AVAudioEngine()

    // --- state guarded by stateQueue ---
    private var audioBuffer = Data()
    private var recordingStartTime: Date?
    private var tapInstalled = false
    private var isCapturing = false
    private var currentConverter: AVAudioConverter?
    private var currentTargetFormat: AVAudioFormat?
    /// The live input format the cached `currentConverter` was built for. Bluetooth
    /// devices (e.g. AirPods) can change rate after capture starts, so we rebuild
    /// the converter when the tap delivers a buffer in a different format.
    private var currentInputFormat: AVAudioFormat?
    private var overflowed = false
    // ------------------------------------

    private var configObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var interruptionHandler: (@Sendable (AudioEngineInterruption) -> Void)?

    // Retained so the configuration-change recovery path can reinstall the tap
    // and re-target the selected device without the caller re-invoking startCapture.
    // All three are read/written under stateQueue.
    private var levelCallback: (@MainActor @Sendable ([Float]) -> Void)?
    private var preferredDeviceUID: String = ""
    /// True while a config-change recovery is in flight, so the burst of
    /// notifications a single route switch emits doesn't stack restarts.
    private var isRecovering = false
    /// Bumped on every start, and as the first thing in every stop. A start or
    /// recovery captures the value at entry and bails if it changed (capture
    /// ended underneath it).
    private var captureGeneration = 0

    private let targetSampleRate: Double = Constants.Audio.sampleRate
    private let targetChannels: AVAudioChannelCount = AVAudioChannelCount(Constants.Audio.channels)

    /// Belt-and-braces cap on captured PCM. The primary safeguard is the
    /// `maxRecordingDuration` timer in `TranscriptionPipeline`; this protects
    /// against a runaway tap callback if the timer is delayed or leaks.
    private static let maxBufferBytes: Int = 50 * 1024 * 1024

    /// False for a level meter: the audio is measured and dropped, so it can
    /// run for as long as its page is open.
    private let keepsAudio: Bool

    init(keepsAudio: Bool = true) {
        self.keepsAudio = keepsAudio
    }

    /// True from a successful start until the capture is stopped or torn down.
    /// Not read off the engine: macOS stops that on a configuration change, some
    /// time before it says so, and it stands still until the recovery is done.
    /// The audio so far is kept then, and a stop has to collect it.
    var isRecording: Bool {
        stateQueue.sync { isCapturing }
    }

    var recordingDuration: TimeInterval {
        stateQueue.sync {
            guard let start = recordingStartTime else { return 0 }
            return Date().timeIntervalSince(start)
        }
    }

    /// Front-load the AUHAL graph build so the first real capture doesn't pay
    /// the CoreAudio cold start. Touching `inputNode` instantiates the input
    /// unit and binds the default device; `prepare()` preallocates render
    /// resources. No tap is installed and the engine is not started, so no
    /// audio I/O runs and the system mic-in-use indicator stays off.
    /// Call only when microphone permission is already granted.
    func prewarm() {
        let inputFormat = hardwareQueue.sync { () -> AVAudioFormat? in
            guard !stateQueue.sync(execute: { tapInstalled }) else { return nil }
            let format = engine.inputNode.outputFormat(forBus: 0)
            engine.prepare()
            return format
        }
        guard let inputFormat else { return }
        Log.audio.notice("Engine prewarmed (input: \(inputFormat.sampleRate, privacy: .public) Hz, \(inputFormat.channelCount, privacy: .public) ch)")
    }

    /// Begin capture. `onInterruption` is invoked (on main) when the engine is
    /// torn down due to a device/route change, system sleep, buffer overflow,
    /// or converter error. Callers should treat it as a terminal error signal
    /// for the current recording.
    func startCapture(
        preferredDeviceUID: String = "",
        levelCallback: @escaping @MainActor @Sendable ([Float]) -> Void,
        onInterruption: @escaping @Sendable (AudioEngineInterruption) -> Void
    ) async throws {
        let already = hardwareQueue.sync { stateQueue.sync { tapInstalled } }
        guard !already else { throw AudioEngineError.alreadyRecording }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: false
        ) else {
            throw AudioEngineError.formatCreationFailed
        }

        let generation = stateQueue.sync {
            audioBuffer = Data()
            if keepsAudio {
                audioBuffer.reserveCapacity(
                    Int(targetSampleRate * Double(Constants.Audio.maxRecordingDuration)) * MemoryLayout<Float>.size
                )
            }
            // Set on the first delivered tap buffer (`handleTap`), not here:
            // engine start can spend 0.2–1.5s settling a Bluetooth route, and
            // counting that as recording time inflates duration, deflates WPM,
            // and lets a near-empty capture pass the min-duration gate.
            recordingStartTime = nil
            currentConverter = nil
            currentInputFormat = nil
            currentTargetFormat = targetFormat
            overflowed = false
            self.levelCallback = levelCallback
            self.preferredDeviceUID = preferredDeviceUID
            isRecovering = false
            captureGeneration += 1
            return captureGeneration
        }
        interruptionHandler = onInterruption

        // Installing the tap and starting the engine can fail on a fresh Bluetooth
        // route: engaging the mic flips AirPods from A2DP (48 kHz, output-only) into
        // HFP (24 kHz, bidirectional), and that switch happens *during* the first
        // `engine.start()`. The tap was installed against the pre-switch 48 kHz node
        // format, so graph init aborts with a format mismatch (-10868) before any
        // buffer is delivered. The first attempt provokes the switch; retrying once
        // the route settles picks up the node's new format and succeeds.
        do {
            try await startEngineWithRetry(
                preferredDeviceUID: preferredDeviceUID, levelCallback: levelCallback, generation: generation
            )
        } catch {
            // Stopped meanwhile: the stop has cleaned up.
            guard isCurrent(generation) else { throw error }
            // Roll back partial state; do not fire interruption handler for a
            // start failure — the throw is the signal. A failed attempt has
            // removed its own tap.
            stateQueue.sync {
                recordingStartTime = nil
                currentConverter = nil
                currentInputFormat = nil
                currentTargetFormat = nil
                audioBuffer = Data()
            }
            interruptionHandler = nil
            throw error
        }

        // Install observers only after a clean start: the A2DP→HFP switch we provoke
        // above fires an AVAudioEngineConfigurationChange, and reacting to it mid-retry
        // would tear down capture just as it's coming up.
        try hardwareQueue.sync {
            guard isCurrent(generation) else { throw AudioEngineError.startAborted }
            stateQueue.sync { isCapturing = true }
            installObservers()
        }
    }

    /// False once the capture that `generation` stands for has been stopped.
    private func isCurrent(_ generation: Int) -> Bool {
        stateQueue.sync { captureGeneration == generation }
    }

    /// Installs the input tap and starts the engine, retrying when a Bluetooth
    /// route switch (notably AirPods dropping into 24 kHz HFP mode as the mic
    /// engages) makes the node's format disagree with the live hardware format and
    /// graph initialization fails with -10868. Each failed attempt provokes — and
    /// then lets settle — the route change, so a later attempt sees a stable format.
    ///
    /// If retries on the existing engine keep failing, the engine instance itself
    /// is replaced: a bad route change can leave the inputNode with a stale
    /// hardware format that `reset()` never flushes, making -10868 permanent for
    /// the life of the instance (and otherwise curable only by relaunching the app).
    private func startEngineWithRetry(
        preferredDeviceUID: String,
        levelCallback: @escaping @MainActor @Sendable ([Float]) -> Void,
        generation: Int,
        maxAttempts: Int = 4
    ) async throws {
        var lastError: Error?
        // Resolve the selected mic once — resolving enumerates every CoreAudio
        // device. Re-resolved only when the engine is replaced, since a device
        // can (dis)appear across the longer backoffs.
        //
        // Fall back to the *explicit* system-default device when the UID is
        // empty or no longer resolves (mic unplugged), and never bind the
        // built-in mic with the lid closed (see `AudioDeviceManager.resolveInput`).
        // `stopCapture` parks the AUHAL on kAudioObjectUnknown to release
        // Bluetooth routes; without an explicit rebind here the reused engine
        // starts with no device and a
        // stale client format, and graph init fails -10868 on every attempt
        // until the instance is replaced — a guaranteed ~750ms of lost speech
        // per dictation. Binding the default (plus the format reconcile in
        // `applyPreferredInputDevice`) restores the known-good start path.
        var preferredDevice = try Self.resolveInputDevice(preferredUID: preferredDeviceUID)

        for attempt in 1...maxAttempts {
            let failure = try hardwareQueue.sync { () throws -> Error? in
                // A stop during a wait below, or just now, has the last word.
                guard isCurrent(generation) else { throw AudioEngineError.startAborted }
                // Attempts 1–2 retry the existing engine (covers the normal HFP
                // settle); from attempt 3 assume the inputNode is stale and rebuild.
                if attempt >= 3 {
                    engine = AVAudioEngine()
                    preferredDevice = try Self.resolveInputDevice(preferredUID: preferredDeviceUID)
                    Log.audio.notice("Replaced AVAudioEngine instance for attempt \(attempt, privacy: .public)/\(maxAttempts, privacy: .public)")
                }
                return try startEngine(on: preferredDevice, levelCallback: levelCallback)
            }
            guard let failure else {
                Log.audio.notice("Engine started (attempt \(attempt, privacy: .public))")
                Log.pipelineSignpost.emitEvent("engine-started")
                return
            }
            lastError = failure
            Log.audio.notice(
                "Engine start attempt \(attempt, privacy: .public)/\(maxAttempts, privacy: .public) failed (\(failure.localizedDescription, privacy: .public)); retrying after route settles"
            )
            if attempt < maxAttempts {
                // Let the provoked Bluetooth route change settle before retrying.
                // Doubling backoff (0.2/0.4/0.8s): HFP switches routinely take
                // longer than the old fixed 0.2s window. Task.sleep (not
                // Thread.sleep) so the caller's actor isn't held hostage — a
                // quick key release must be able to run stop/cancel meanwhile.
                try? await Task.sleep(nanoseconds: UInt64(0.2 * pow(2.0, Double(attempt - 1)) * 1_000_000_000))
            }
        }

        throw lastError ?? AudioEngineError.inputUnavailable
    }

    /// On `hardwareQueue`. One attempt to install the tap and start the engine.
    /// Returns why the engine did not start, with the tap gone again, or nil.
    private func startEngine(
        on device: AudioDeviceID?, levelCallback: @escaping @MainActor @Sendable ([Float]) -> Void
    ) throws -> Error? {
        let inputNode = engine.inputNode
        applyPreferredInputDevice(device, to: inputNode)

        // Re-read the live input format each attempt; a prior failed start may
        // have flipped the device into a new sample rate.
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioEngineError.inputUnavailable
        }

        // `format: nil` taps the node's *live* format at install time; the
        // converter is built lazily in `handleTap` from the buffer's actual
        // format, so a rate change after this point is still handled.
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            self?.handleTap(buffer: buffer, levelCallback: levelCallback)
        }
        stateQueue.sync { tapInstalled = true }

        do {
            try engine.start()
            return nil
        } catch {
            removeTapIfInstalled()
            engine.reset()
            return error
        }
    }

    /// On `hardwareQueue`.
    private func removeTapIfInstalled() {
        guard stateQueue.sync(execute: { tapInstalled }) else { return }
        engine.inputNode.removeTap(onBus: 0)
        stateQueue.sync { tapInstalled = false }
    }

    /// Lets go of the microphone. Raise `captureGeneration` first.
    private func releaseHardware() {
        hardwareQueue.sync {
            removeObservers()
            removeTapIfInstalled()
            unbindInputDevice()
            #if DEBUG
            // Holds the stop open, for E2E runs of what macOS reports in that
            // time: -debugMicrophoneStopDelay '<real>0.4</real>'.
            Thread.sleep(forTimeInterval: UserDefaults.standard.double(forKey: "debugMicrophoneStopDelay"))
            #endif
            if engine.isRunning { engine.stop() }
        }
    }

    /// The device to bind for this capture (see `AudioDeviceManager.resolveInput`).
    /// Returns nil only when no input device exists at all, and throws when
    /// that is the built-in microphone with the lid closed: recording from it
    /// would capture nothing but silence.
    private static func resolveInputDevice(preferredUID: String) throws -> AudioDeviceID? {
        let asked = preferredUID.isEmpty ? "System Default" : preferredUID
        switch AudioDeviceManager.resolveInput(preferredUID: preferredUID) {
        case .device(let device, let replacesClosedBuiltIn):
            let why = replacesClosedBuiltIn ? ", standing in for the built-in microphone, off with the lid closed" : ""
            Log.audio.notice("Input device: \(device.name, privacy: .public) (\(device.uid, privacy: .public)) for \(asked, privacy: .public)\(why, privacy: .public)")
            return device.id
        case .builtInOffLidClosed:
            Log.audio.error("No input device for \(asked, privacy: .public): the built-in microphone is off with the lid closed")
            throw AudioEngineError.builtInMicrophoneOffLidClosed
        case .none:
            Log.audio.error("No input device is connected")
            return nil
        }
    }

    private func handleTap(
        buffer: AVAudioPCMBuffer,
        levelCallback: @escaping @MainActor @Sendable ([Float]) -> Void
    ) {
        let (cachedConverter, cachedInputFormat, targetFormat, isOverflowed) = stateQueue.sync {
            // First delivered buffer marks the true start of capture. Only set
            // when nil so a mid-capture recovery restart keeps the original
            // clock; `stopCapture`/start-failure rollback clear it.
            if recordingStartTime == nil {
                recordingStartTime = Date()
            }
            return (currentConverter, currentInputFormat, currentTargetFormat, overflowed)
        }
        guard !isOverflowed else { return }
        guard let targetFormat = targetFormat else { return }

        guard buffer.format.sampleRate > 0 else { return }

        // Mix a multi-channel input down to mono before conversion, rather than
        // letting AVAudioConverter do it. It has no downmix for an arbitrary
        // channel count, and an explicit channel map can only *pick* one
        // channel: on the MacBook Pro's 3-microphone array channel 0 is a raw
        // element roughly 200x quieter than the mixed signal, which left
        // dictation technically working but with almost no headroom. Averaging
        // the elements keeps the level and partially cancels incoherent noise.
        let source = Self.downmixedToMono(buffer) ?? buffer
        let inputFormat = source.format

        // Build (or rebuild) the converter from the buffer's *actual* format. The
        // live input rate can differ from what the node reported at install time —
        // and Bluetooth devices may change it mid-recording — so key the cached
        // converter on the format we last saw.
        let converter: AVAudioConverter
        if let cachedConverter = cachedConverter, cachedInputFormat == inputFormat {
            converter = cachedConverter
        } else {
            guard let newConverter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                Log.audio.error("Failed to create converter for input format \(inputFormat, privacy: .public)")
                fireInterruption(.conversionFailed("Unsupported input format"))
                return
            }
            // Fallback for a buffer `downmixedToMono` could not handle (not
            // 32-bit float, or interleaved). Without a map, a mismatched
            // channel count converts every sample to zero and reports no error
            // at all, so a map is still better than nothing here.
            if inputFormat.channelCount != targetFormat.channelCount {
                newConverter.channelMap = (0..<Int(targetFormat.channelCount)).map { NSNumber(value: $0) }
            }
            Log.audio.notice("Converter built: \(inputFormat.channelCount, privacy: .public) ch @ \(inputFormat.sampleRate, privacy: .public) Hz -> \(targetFormat.channelCount, privacy: .public) ch @ \(targetFormat.sampleRate, privacy: .public) Hz, channelMap \(newConverter.channelMap, privacy: .public)")
            stateQueue.sync {
                currentConverter = newConverter
                currentInputFormat = inputFormat
            }
            converter = newConverter
        }

        let frameCapacity = AVAudioFrameCount(
            max(1, ceil(Double(source.frameLength) * self.targetSampleRate / inputFormat.sampleRate))
        )
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else {
            return
        }

        var error: NSError?
        converter.convert(to: converted, error: &error) { _, outStatus in
            outStatus.pointee = .haveData
            return source
        }

        if let error = error {
            Log.audio.error("Audio converter failed: \(error.localizedDescription, privacy: .public)")
            fireInterruption(.conversionFailed(error.localizedDescription))
            return
        }

        guard let channelData = converted.floatChannelData else { return }
        let frameLength = Int(converted.frameLength)
        guard frameLength > 0 else { return }

        let byteCount = frameLength * MemoryLayout<Float>.size
        let samples = channelData[0]

        var didOverflow = false
        stateQueue.sync {
            guard keepsAudio else { return }
            let projected = audioBuffer.count + byteCount
            if projected > AudioEngine.maxBufferBytes {
                overflowed = true
                didOverflow = true
                return
            }
            samples.withMemoryRebound(to: UInt8.self, capacity: byteCount) { bytes in
                audioBuffer.append(bytes, count: byteCount)
            }
        }

        if didOverflow {
            Log.audio.error("Audio buffer exceeded \(AudioEngine.maxBufferBytes) bytes — stopping capture")
            fireInterruption(.bufferOverflow)
            return
        }

        let levels = computeLevels(from: samples, count: frameLength)
        Task { @MainActor in
            levelCallback(levels)
        }
    }

    /// Averages every channel of a float, non-interleaved buffer into one.
    ///
    /// Returns nil when the buffer is already mono or is not in a layout we can
    /// mix (the caller then falls back to the converter's channel map).
    private static func downmixedToMono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let channels = Int(buffer.format.channelCount)
        guard channels > 1,
              buffer.format.commonFormat == .pcmFormatFloat32,
              !buffer.format.isInterleaved,
              let input = buffer.floatChannelData,
              let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: buffer.format.sampleRate,
                                             channels: 1,
                                             interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat,
                                          frameCapacity: buffer.frameCapacity),
              let output = mono.floatChannelData
        else { return nil }

        let frames = Int(buffer.frameLength)
        let scale = 1 / Float(channels)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels { sum += input[channel][frame] }
            output[0][frame] = sum * scale
        }
        mono.frameLength = buffer.frameLength
        return mono
    }

    private func fireInterruption(_ reason: AudioEngineInterruption) {
        // Always deliver on main so the pipeline can mutate UI state safely.
        let handler = interruptionHandler
        DispatchQueue.main.async {
            handler?(reason)
        }
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        // object: nil, not the current engine — the instance can be replaced
        // during -10868 recovery, and an observer bound to the old instance
        // would silently stop firing. This is the app's only AVAudioEngine.
        configObserver = nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            // Where it is posted: a post waits for its observers, and it can
            // come from a call on `hardwareQueue` that the main thread waits for.
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            self.handleConfigurationChange()
        }

        let wsNC = NSWorkspace.shared.notificationCenter
        sleepObserver = wsNC.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            Log.audio.notice("System will sleep — tearing down capture")
            // Not on the main thread, which the audio system may be waiting for.
            let generation = self.stateQueue.sync { self.captureGeneration }
            Task.detached(priority: .userInitiated) { self.tearDown(reason: .systemSleep, generation: generation) }
        }
    }

    private func removeObservers() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if let observer = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            sleepObserver = nil
        }
    }

    /// Routes capture to the resolved microphone (user-selected, or the system
    /// default via `resolveInputDevice`). nil — no input device at all — leaves
    /// the AUHAL binding untouched.
    private func applyPreferredInputDevice(_ deviceID: AudioDeviceID?, to inputNode: AVAudioInputNode) {
        guard let deviceID,
              let audioUnit = inputNode.audioUnit else { return }
        var mutableID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            Log.audio.error("Failed to set input device (\(status, privacy: .public)); using default")
            return
        }

        // Switching `CurrentDevice` flips the underlying device but leaves the
        // AUHAL's cached output stream format at the previous device's rate
        // (e.g. 48 kHz). A `format: nil` tap then adopts that stale rate while
        // the new device runs at, say, 44.1 kHz — graph init aborts with -10868
        // before any buffer arrives. Re-point the node's output format at the
        // new device's actual rate so the tap and graph agree.
        reconcileInputFormat(audioUnit)
    }

    /// Make the input AUHAL's client (output-scope) format on the input element
    /// match the device's live hardware format, so `inputNode.outputFormat(forBus:0)`
    /// — and the `format: nil` tap built from it — agree with the HW. Without this,
    /// a device switch leaves the client format at the prior device's rate (e.g.
    /// 48 kHz over a 44.1 kHz HW input) and graph init aborts with -10868.
    ///
    /// AUHAL element 1 is the input (microphone) bus: input scope = the hardware
    /// format, output scope = the format delivered to the app. (Element 0 is the
    /// disabled speaker bus — setting a format there returns -10868.)
    private func reconcileInputFormat(_ audioUnit: AudioUnit) {
        let inputElement: AudioUnitElement = 1

        // Read the true hardware format off the input scope of the input element.
        var hwFormat = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let getStatus = AudioUnitGetProperty(
            audioUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            inputElement,
            &hwFormat,
            &size
        )
        guard getStatus == noErr, hwFormat.mSampleRate > 0 else {
            Log.audio.error("Failed to read HW input format (\(getStatus, privacy: .public))")
            return
        }

        // Read the current client format; skip if the sample rate already agrees.
        var clientFormat = AudioStreamBasicDescription()
        var clientSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(
            audioUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            inputElement,
            &clientFormat,
            &clientSize
        ) == noErr else { return }
        guard clientFormat.mSampleRate != hwFormat.mSampleRate else { return }

        // Match the client rate to HW; keep our existing channel/packetisation by
        // copying only the sample rate (AVAudioEngine derives the rest).
        clientFormat.mSampleRate = hwFormat.mSampleRate
        let setStatus = AudioUnitSetProperty(
            audioUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            inputElement,
            &clientFormat,
            clientSize
        )
        if setStatus != noErr {
            // Non-fatal: fall through to the retry loop, which may still settle.
            Log.audio.error("Failed to set client input format to \(hwFormat.mSampleRate, privacy: .public) Hz (\(setStatus, privacy: .public))")
        } else {
            Log.audio.notice("Reconciled input format to \(hwFormat.mSampleRate, privacy: .public) Hz")
        }
    }

    /// Release the input node's device binding by pointing the AUHAL at
    /// `kAudioObjectUnknown`. Without this, the engine keeps the chosen device
    /// claimed after `stop()`, which parks Bluetooth mics (e.g. AirPods) in
    /// degraded 24 kHz HFP — system audio stays muffled until something else
    /// resets the route. Releasing the binding lets macOS return them to
    /// high-quality A2DP. Harmless for wired/built-in devices (resets to default).
    private func unbindInputDevice() {
        guard let audioUnit = engine.inputNode.audioUnit else { return }
        var unknown = AudioDeviceID(kAudioObjectUnknown)
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &unknown,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            Log.audio.error("Failed to unbind input device (\(status, privacy: .public))")
        }
    }

    /// Handle an `AVAudioEngineConfigurationChange`. This fires both when the
    /// user genuinely swaps the active device mid-recording AND when a freshly
    /// engaged Bluetooth route is still settling — AirPods flip into 24 kHz HFP a
    /// beat *after* `engine.start()` returned, emitting this notification once the
    /// switch completes. Apple requires the engine be restarted after this
    /// notification, so rather than abort, rebuild the tap on the new route and
    /// restart capture (the buffer continues, the converter rebuilds lazily from
    /// the new format). Only if the restart fails do we surface `.deviceChanged`
    /// (device truly gone) or `.microphoneOff` (the lid closed over it).
    private func handleConfigurationChange() {
        let capture = stateQueue.sync { () -> (callback: @MainActor @Sendable ([Float]) -> Void, uid: String, generation: Int)? in
            guard isCapturing, !isRecovering, let levelCallback else { return nil }
            isRecovering = true
            return (levelCallback, preferredDeviceUID, captureGeneration)
        }
        guard let (callback, uid, generation) = capture else { return }
        Log.audio.notice("AVAudioEngine configuration change — attempting recovery")

        // Off the main actor: the settle wait + retry must not stall the UI
        // run loop. Detached so it doesn't inherit the notification's context.
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }

            // Coalesce the burst of notifications a single route switch emits, and
            // let the route reach its final format before we re-read it.
            try? await Task.sleep(nanoseconds: 150_000_000)

            // Every step checks that the capture has not ended meanwhile. The
            // stop has then cleaned up, and a new capture may be running.
            self.hardwareQueue.sync {
                guard self.isCurrent(generation) else { return }
                self.removeTapIfInstalled()
                self.engine.reset()
            }

            do {
                try await self.startEngineWithRetry(preferredDeviceUID: uid, levelCallback: callback, generation: generation)
                let recovered = self.stateQueue.sync { () -> Bool in
                    guard self.captureGeneration == generation else { return false }
                    self.isRecovering = false
                    return true
                }
                if recovered { Log.audio.notice("Recovered capture after configuration change") }
            } catch {
                guard self.isCurrent(generation) else { return }
                Log.audio.error("Failed to recover after configuration change: \(error.localizedDescription, privacy: .public)")
                if case AudioEngineError.builtInMicrophoneOffLidClosed = error {
                    self.tearDown(reason: .microphoneOff, generation: generation)
                } else {
                    self.tearDown(reason: .deviceChanged, generation: generation)
                }
            }
        }
    }

    /// Force-stop the engine and notify the pipeline with `reason`, unless the
    /// capture has ended by itself meanwhile.
    private func tearDown(reason: AudioEngineInterruption, generation: Int) {
        guard endCapture(ifCurrent: generation) else { return }
        releaseHardware()
        interruptionHandler?(reason)
    }

    /// Marks the capture as ended. Letting go of the microphone makes macOS
    /// report a configuration change; it has to find no capture to recover, or
    /// the microphone comes back on.
    @discardableResult
    private func endCapture(ifCurrent generation: Int? = nil) -> Bool {
        stateQueue.sync {
            if let generation, generation != captureGeneration { return false }
            captureGeneration += 1
            isCapturing = false
            isRecovering = false
            levelCallback = nil
            return true
        }
    }

    @discardableResult
    func stopCapture() -> Data {
        endCapture()
        releaseHardware()
        interruptionHandler = nil

        return stateQueue.sync {
            let result = audioBuffer
            audioBuffer = Data()
            recordingStartTime = nil
            currentConverter = nil
            currentInputFormat = nil
            currentTargetFormat = nil
            overflowed = false
            return result
        }
    }

    private func computeLevels(from samples: UnsafePointer<Float>, count: Int, barCount: Int = 15) -> [Float] {
        guard count > 0 else { return Array(repeating: 0, count: barCount) }

        let chunkSize = max(count / barCount, 1)
        var levels = Array(repeating: Float(0), count: barCount)

        for i in 0..<barCount {
            let start = i * chunkSize
            let end = min(start + chunkSize, count)
            guard start < end else { continue }

            var rms: Float = 0
            vDSP_measqv(samples.advanced(by: start), 1, &rms, vDSP_Length(end - start))
            rms = sqrtf(rms)

            let normalized = min(rms * 5.0, 1.0)
            levels[i] = normalized
        }

        return levels
    }

    deinit {
        removeObservers()
        if engine.isRunning { engine.stop() }
    }
}

enum AudioEngineError: Error, LocalizedError {
    case alreadyRecording
    case formatCreationFailed
    case converterCreationFailed
    case inputUnavailable
    /// Capture was stopped (quick release / teardown) while the engine start
    /// was still settling a route change — not a user-visible failure.
    case startAborted
    /// The lid is closed and the built-in microphone, cut off in hardware, is
    /// the one the user chose or the only one connected.
    case builtInMicrophoneOffLidClosed

    var errorDescription: String? {
        switch self {
        case .alreadyRecording: return "Recording is already in progress"
        case .formatCreationFailed: return "Failed to create target audio format"
        case .converterCreationFailed: return "Failed to create audio converter"
        case .inputUnavailable: return "Microphone input is unavailable"
        case .startAborted: return "Capture start aborted by stop"
        case .builtInMicrophoneOffLidClosed: return "The built-in microphone is off while the lid is closed"
        }
    }

    /// What the floating indicator shows when capture cannot start. It has
    /// room for about 22 characters.
    var indicatorMessage: String {
        switch self {
        case .builtInMicrophoneOffLidClosed: return "No sound from the mic"
        default: return "Microphone unavailable"
        }
    }
}
