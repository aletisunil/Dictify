import Foundation

/// Wire format of the VoiceStick BLE push-to-talk device, protocol v2.
///
/// Ported from the VoiceStick reference client (MIT, github.com/78/voicestick,
/// `desktop/macos/Sources/VoiceStickApp/BleProtocol.swift`). Only the parts
/// Dictify needs are here: the GATT identifiers, control framing, and the input
/// and audio stream frames.
///
/// Every multi-byte field is little-endian.
enum StickProtocol {
    static let version: UInt8 = 2
    static let maxControlMessageBytes = 1024

    // MARK: - GATT

    static let serviceUUID     = "8F2F0B84-6E6F-4B23-88F7-3A3CEAFC5100"
    static let streamTXUUID    = "8F2F0B84-6E6F-4B23-88F7-3A3CEAFC5101"
    static let controlTXUUID   = "8F2F0B84-6E6F-4B23-88F7-3A3CEAFC5102"
    static let controlRXUUID   = "8F2F0B84-6E6F-4B23-88F7-3A3CEAFC5103"
    /// Advertised while the device is unpaired. Reading it forces the macOS bond.
    static let pairingAdUUID   = "8F2F0B84-6E6F-4B23-88F7-3A3CEAFC5106"
    /// Advertised by a device that is already bonded to this Mac.
    static let reconnectAdUUID = "8F2F0B84-6E6F-4B23-88F7-3A3CEAFC5107"
    static let authorizedUUID  = "8F2F0B84-6E6F-4B23-88F7-3A3CEAFC5108"
    static let streamRXUUID    = "8F2F0B84-6E6F-4B23-88F7-3A3CEAFC5109"

    // MARK: - Frame types

    static let typeAudioIn: UInt8     = 0x01
    static let typeImu: UInt8         = 0x03
    static let typeInput: UInt8       = 0x04
    static let typeControlJSON: UInt8 = 0x10
    static let typeControlChunk: UInt8 = 0x1F

    // MARK: - Audio flags

    /// First frame of an utterance.
    static let audioFlagStart: UInt8 = 0x01
    /// Last frame of an utterance.
    static let audioFlagEnd: UInt8   = 0x02
    static let audioFlagFlush: UInt8 = 0x04

    // MARK: - Little-endian readers

    static func u16(_ d: Data, _ offset: Int) -> UInt16 {
        let base = d.startIndex + offset
        return UInt16(d[base]) | (UInt16(d[base + 1]) << 8)
    }

    static func u32(_ d: Data, _ offset: Int) -> UInt32 {
        let base = d.startIndex + offset
        return UInt32(d[base])
            | (UInt32(d[base + 1]) << 8)
            | (UInt32(d[base + 2]) << 16)
            | (UInt32(d[base + 3]) << 24)
    }

    // MARK: - Control framing

    /// Splits one JSON control message into frames that fit `maximumWriteLength`.
    ///
    /// A message that fits goes out as a single `typeControlJSON` frame. A longer
    /// one is chunked into `typeControlChunk` frames carrying a message id, a
    /// chunk index and the chunk count, which the device reassembles in order.
    static func encodeControlFrames(json: Data,
                                    maximumWriteLength: Int,
                                    messageID: inout UInt8) -> [Data] {
        guard !json.isEmpty, json.count <= maxControlMessageBytes else { return [] }
        let maxWrite = max(maximumWriteLength, 20)

        if 4 + json.count <= maxWrite {
            var frame = Data([version, typeControlJSON])
            frame.append(UInt8(json.count & 0xFF))
            frame.append(UInt8((json.count >> 8) & 0xFF))
            frame.append(json)
            return [frame]
        }

        let maxSlice = max(maxWrite - 7, 13)
        let total = (json.count + maxSlice - 1) / maxSlice
        guard total >= 2, total <= 255 else { return [] }
        let msgID = messageID
        messageID &+= 1

        var frames: [Data] = []
        frames.reserveCapacity(total)
        var offset = 0
        for index in 0..<total {
            let end = min(offset + maxSlice, json.count)
            let slice = json.subdata(in: (json.startIndex + offset)..<(json.startIndex + end))
            let payloadLen = 3 + slice.count
            var frame = Data([version, typeControlChunk])
            frame.append(UInt8(payloadLen & 0xFF))
            frame.append(UInt8((payloadLen >> 8) & 0xFF))
            frame.append(msgID)
            frame.append(UInt8(index))
            frame.append(UInt8(total))
            frame.append(slice)
            frames.append(frame)
            offset = end
        }
        return frames
    }

    // MARK: - Stream frames

    struct InputFrame: Equatable {
        let streamID: UInt16
        let seq: UInt16
        let timestampMs: UInt32
        /// One bit per button, indexed the same as `device.get_info`'s `buttons`.
        let buttonsMask: UInt32
    }

    struct AudioFrame: Equatable {
        let streamID: UInt16
        let seq: UInt32
        let timestampMs: UInt32
        let flags: UInt8
        let payload: Data

        var isStart: Bool { flags & audioFlagStart != 0 }
        var isEnd: Bool { flags & audioFlagEnd != 0 }
        var isFlush: Bool { flags & audioFlagFlush != 0 }
    }

    /// Note the trap: in an audio frame bytes 2..<4 hold the *header* length,
    /// while in an input or IMU frame the same bytes hold the *payload* length.
    static func parseAudioFrame(_ d: Data) -> AudioFrame? {
        guard d.count >= 18, d[d.startIndex] == version,
              d[d.startIndex + 1] == typeAudioIn else { return nil }
        let headerLength = Int(u16(d, 2))
        guard headerLength >= 18, d.count >= headerLength else { return nil }
        let payloadLength = Int(u16(d, 16))
        guard d.count >= headerLength + payloadLength else { return nil }
        return AudioFrame(
            streamID: u16(d, 4),
            seq: u32(d, 8),
            timestampMs: u32(d, 12),
            flags: d[d.startIndex + 6],
            payload: d.subdata(in: (d.startIndex + headerLength)..<(d.startIndex + headerLength + payloadLength))
        )
    }

    static func parseInputFrame(_ d: Data) -> InputFrame? {
        guard d.count >= 16, d[d.startIndex] == version,
              d[d.startIndex + 1] == typeInput else { return nil }
        let payloadLength = Int(u16(d, 2))
        guard payloadLength >= 12, d.count >= 4 + payloadLength else { return nil }
        return InputFrame(streamID: u16(d, 4),
                          seq: u16(d, 6),
                          timestampMs: u32(d, 8),
                          buttonsMask: u32(d, 12))
    }

    /// Reassembles control notifications into whole JSON messages.
    ///
    /// A `typeControlJSON` frame is complete on its own. Chunked frames must
    /// arrive in order, with one message id, inside `timeout`; anything else
    /// drops the partial message rather than splicing mismatched halves.
    struct ControlReassembler {
        private var active = false
        private var messageID: UInt8 = 0
        private var nextIndex: UInt8 = 0
        private var count: UInt8 = 0
        private var buffer = Data()
        private var startedAt: TimeInterval = 0
        private let timeout: TimeInterval = 2.0

        mutating func reset() {
            active = false
            buffer.removeAll(keepingCapacity: true)
        }

        mutating func receive(_ d: Data,
                              now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Data? {
            guard d.count >= 4, d[d.startIndex] == StickProtocol.version else { return nil }
            let type = d[d.startIndex + 1]
            let payloadLen = Int(StickProtocol.u16(d, 2))
            guard d.count >= 4 + payloadLen else { return nil }

            if type == StickProtocol.typeControlJSON {
                guard payloadLen > 0, payloadLen <= StickProtocol.maxControlMessageBytes else { return nil }
                return d.subdata(in: (d.startIndex + 4)..<(d.startIndex + 4 + payloadLen))
            }

            guard type == StickProtocol.typeControlChunk, payloadLen >= 3 else { return nil }
            let msgID = d[d.startIndex + 4]
            let index = d[d.startIndex + 5]
            let total = d[d.startIndex + 6]
            let slice = d.subdata(in: (d.startIndex + 7)..<(d.startIndex + 4 + payloadLen))
            guard total >= 2, index < total else { reset(); return nil }

            if index == 0 {
                guard slice.count <= StickProtocol.maxControlMessageBytes else { reset(); return nil }
                active = true
                messageID = msgID
                nextIndex = 1
                count = total
                startedAt = now
                buffer = slice
                return nil
            }

            guard active, msgID == messageID, index == nextIndex, total == count,
                  now - startedAt <= timeout,
                  buffer.count + slice.count <= StickProtocol.maxControlMessageBytes
            else { reset(); return nil }

            buffer.append(slice)
            nextIndex += 1
            if nextIndex == count {
                let complete = buffer
                reset()
                return complete
            }
            return nil
        }
    }
}
