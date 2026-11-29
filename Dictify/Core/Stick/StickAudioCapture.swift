import AVFoundation
import Foundation

/// Decodes the Opus frames a VoiceStick sends over BLE and presents them to
/// `TranscriptionPipeline` as an ordinary capture source.
///
/// The device decides when to capture: the audio stream is opened once with
/// `trigger: {mode: button_hold, button: primary}`, so frames arrive only while
/// the button is held and carry start and end flags of their own. This class
/// therefore never asks the device to start or stop - it collects whatever
/// arrives and hands the finished utterance over on `stopCapture()`.
///
/// Decoding uses AudioToolbox's Opus decoder through `AVAudioConverter`, so
/// there is no libopus dependency. Output is 32-bit float, mono, at the
/// device's own 16 kHz, which is already `Constants.Audio.sampleRate` - no
/// resampling anywhere in the path.
final class StickAudioCapture: @unchecked Sendable {
    /// `device.get_info` reports 60 ms frames at 16 kHz: 960 samples a packet.
    private static let framesPerPacket = 960
    private static let maximumPacketBytes = 1024

    private let state = DispatchQueue(label: "com.dictify.stick.capture")
    private let opusFormat: AVAudioFormat
    private let pcmFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let input: AVAudioCompressedBuffer
    private let output: AVAudioPCMBuffer

    /// Guarded by `state`.
    private var utterance = Data()
    private var armed = false
    private var sampleCount = 0
    private var levelCallback: (@MainActor @Sendable ([Float]) -> Void)?

    init?() {
        var source = AudioStreamBasicDescription(
            mSampleRate: Constants.Audio.sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: Constants.Audio.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let opusFormat = AVAudioFormat(streamDescription: &source),
              let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: Constants.Audio.sampleRate,
                                            channels: AVAudioChannelCount(Constants.Audio.channels),
                                            interleaved: false),
              let converter = AVAudioConverter(from: opusFormat, to: pcmFormat),
              let output = AVAudioPCMBuffer(pcmFormat: pcmFormat,
                                            frameCapacity: AVAudioFrameCount(Self.framesPerPacket * 2))
        else {
            Log.stick.error("the system Opus decoder is unavailable")
            return nil
        }
        self.opusFormat = opusFormat
        self.pcmFormat = pcmFormat
        self.converter = converter
        self.output = output
        self.input = AVAudioCompressedBuffer(format: opusFormat,
                                             packetCapacity: 1,
                                             maximumPacketSize: Self.maximumPacketBytes)
    }

    // MARK: - Frames in

    /// Call for every audio frame the link delivers, armed or not. Frames that
    /// arrive before `startCapture` are kept: the device begins capturing the
    /// moment the button goes down, which can beat the button event up the
    /// stack, and dropping that lead-in would clip the first syllable.
    func receive(_ frame: StickProtocol.AudioFrame) {
        if frame.isStart {
            state.sync {
                utterance = Data()
                sampleCount = 0
            }
            converter.reset()
        }
        guard !frame.payload.isEmpty else { return }
        guard let pcm = decode(frame.payload) else { return }

        let bars = Self.levels(from: pcm)
        let callback: (@MainActor @Sendable ([Float]) -> Void)? = state.sync {
            utterance.append(pcm)
            sampleCount += pcm.count / MemoryLayout<Float>.size
            return levelCallback
        }
        if let callback, let bars {
            Task { @MainActor in callback(bars) }
        }
    }

    private func decode(_ packet: Data) -> Data? {
        guard packet.count <= Self.maximumPacketBytes else {
            Log.stick.error("opus packet of \(packet.count, privacy: .public) bytes is over the buffer size")
            return nil
        }
        packet.withUnsafeBytes { raw in
            input.data.copyMemory(from: raw.baseAddress!, byteCount: packet.count)
        }
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(packet.count)
        )

        var served = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if served {
                outStatus.pointee = .noDataNow
                return nil
            }
            served = true
            outStatus.pointee = .haveData
            return self.input
        }

        guard status == .haveData || status == .inputRanDry else {
            Log.stick.error("opus decode failed: \(conversionError?.localizedDescription ?? "status \(status.rawValue)", privacy: .public)")
            return nil
        }
        guard output.frameLength > 0, let channel = output.floatChannelData?[0] else { return nil }
        return Data(bytes: channel, count: Int(output.frameLength) * MemoryLayout<Float>.size)
    }

    /// Fifteen RMS bars, matching what `AudioEngine` feeds the indicator.
    private static func levels(from pcm: Data, barCount: Int = 15) -> [Float]? {
        let count = pcm.count / MemoryLayout<Float>.size
        guard count >= barCount else { return nil }
        return pcm.withUnsafeBytes { raw -> [Float] in
            let samples = raw.bindMemory(to: Float.self)
            let per = count / barCount
            return (0..<barCount).map { bar in
                var sum: Float = 0
                for i in (bar * per)..<((bar + 1) * per) { sum += samples[i] * samples[i] }
                return min(1, sqrt(sum / Float(per)) * 3)
            }
        }
    }
}

// MARK: - AudioCaptureSource

extension StickAudioCapture: AudioCaptureSource {
    var isRecording: Bool { state.sync { armed } }

    var recordingDuration: TimeInterval {
        state.sync { Double(sampleCount) / Constants.Audio.sampleRate }
    }

    func startCapture(
        preferredDeviceUID: String,
        levelCallback: @escaping @MainActor @Sendable ([Float]) -> Void,
        onInterruption: @escaping @Sendable (AudioEngineInterruption) -> Void
    ) async throws {
        state.sync {
            armed = true
            self.levelCallback = levelCallback
        }
    }

    func stopCapture() -> Data {
        state.sync {
            armed = false
            levelCallback = nil
            let result = utterance
            utterance = Data()
            sampleCount = 0
            return result
        }
    }
}
