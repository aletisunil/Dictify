import CoreBluetooth
import Foundation

/// Bluetooth LE link to a VoiceStick push-to-talk device.
///
/// Main-actor isolated. The central is created on the main queue, so every
/// CoreBluetooth callback already arrives on the main thread and the delegate
/// methods assert that isolation rather than hopping asynchronously - the same
/// approach `KeyMonitor` takes with its NSEvent monitors.
///
/// The connection sequence the device expects:
///   1. scan for the service, pairing or reconnect UUID
///   2. connect, then read the authorized characteristic, which forces the
///      macOS bond (the device must be in pairing mode the first time)
///   3. subscribe to the stream and control characteristics
///   4. `device.get_info` for the button names and audio capabilities
///   5. `stream.start {"kind":"input"}`, renewed on a lease, for button events
@MainActor
final class StickLink: NSObject {
    enum State: Equatable {
        case stopped
        case bluetoothOff
        case unauthorized
        case searching
        case connecting
        case ready(deviceName: String)

        var isReady: Bool { if case .ready = self { return true }; return false }

        /// Shown in the Experimental settings page.
        var label: String {
            switch self {
            case .stopped: return "Off"
            case .bluetoothOff: return "Bluetooth is off"
            case .unauthorized: return "Bluetooth not permitted"
            case .searching: return "Looking for a device"
            case .connecting: return "Connecting"
            case .ready(let name): return "Connected to \(name)"
            }
        }
    }

    struct Battery: Equatable {
        let percent: Int
        let charging: Bool
        let usbPowered: Bool
    }

    struct AudioCapabilities: Equatable {
        let codecs: [String]
        let sampleRates: [Int]
        let channels: [Int]
        let frameMs: [Int]
        let triggers: [String]
    }

    /// Button id (from `device.get_info`) and whether it went down.
    var onButton: ((String, Bool) -> Void)?
    var onAudioFrame: ((StickProtocol.AudioFrame) -> Void)?
    var onStateChange: ((State) -> Void)?

    private(set) var state: State = .stopped {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    private(set) var buttons: [String] = []
    private(set) var audioCapabilities: AudioCapabilities?
    private(set) var firmwareVersion: String?
    private(set) var battery: Battery?
    var onBatteryChange: ((Battery) -> Void)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var characteristics: [String: CBCharacteristic] = [:]
    private var reassembler = StickProtocol.ControlReassembler()

    private var nextRPCID = 1
    private var messageID: UInt8 = 0
    private var pending: [Int: ([String: Any]?) -> Void] = [:]
    private var buttonsMask: UInt32 = 0
    private var inputStreamID: UInt16?
    private var audioStreamID: UInt16?
    private var renewTimer: Timer?
    /// True between `start()` and `stop()`. Every path that would scan or
    /// reconnect checks it, so switching the feature off in Experimental
    /// settings actually stays off: a disconnect callback or a Bluetooth
    /// power cycle must not quietly bring the link back up.
    private var isRunning = false
    /// In-flight guards. The bring-up RPCs are retried from more than one
    /// place now (a closed stream, the renew watchdog), and the device opens a
    /// second stream if asked twice.
    private var isRequestingDeviceInfo = false
    private var isOpeningInputStream = false
    private var isOpeningAudioStream = false

    // MARK: - Lifecycle

    func start() {
        isRunning = true
        guard central == nil else {
            if central?.state == .poweredOn { scan() }
            return
        }
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func stop() {
        isRunning = false
        renewTimer?.invalidate()
        renewTimer = nil
        central?.stopScan()
        // Before tearing the link down: a button still held has to be let go,
        // or the recording session it opened never ends.
        releaseHeldButtons()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        characteristics = [:]
        pending = [:]
        inputStreamID = nil
        audioStreamID = nil
        isRequestingDeviceInfo = false
        isOpeningInputStream = false
        isOpeningAudioStream = false
        state = .stopped
    }

    /// Emits an "up" for every button currently held.
    ///
    /// `KeyMonitor` tracks the stick as one of several trigger sources and ends
    /// a dictation when the *last* source releases. A hold that ends with a
    /// disconnect, or with the feature being switched off, therefore has to be
    /// reported as a release: without it the source stays latched, the session
    /// runs to the recording cap, and `fn` cannot end it either.
    private func releaseHeldButtons() {
        let held = buttonsMask
        buttonsMask = 0
        guard held != 0 else { return }
        for bit in 0..<32 where held & (1 << UInt32(bit)) != 0 {
            guard bit < buttons.count else { continue }
            Log.stick.notice("releasing held button \(self.buttons[bit], privacy: .public)")
            onButton?(buttons[bit], false)
        }
    }

    /// Drops the connection and scans again.
    ///
    /// Bring-up is a chain of RPCs (bond read, `device.get_info`,
    /// `stream.start`), and any link in it can simply not answer. Nothing then
    /// moves the link along, so it sits in `.connecting` for good. Rather than
    /// retry one step, start the whole sequence over.
    private func restartBringUp(_ why: String) {
        guard isRunning else { return }
        Log.stick.error("bring-up stalled (\(why, privacy: .public)) - dropping the link to retry")
        releaseHeldButtons()
        pending = [:]
        characteristics = [:]
        inputStreamID = nil
        audioStreamID = nil
        isRequestingDeviceInfo = false
        isOpeningInputStream = false
        isOpeningAudioStream = false
        if let p = peripheral {
            peripheral = nil
            central?.cancelPeripheralConnection(p)
        }
        // The cancel normally lands in `didDisconnectPeripheral`, which scans.
        // Scan on a delay as well, for the case where it does not: `scan()`
        // no-ops once a connection is up again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated { self?.scan() }
        }
    }

    private func scan() {
        guard isRunning, peripheral == nil, let central, central.state == .poweredOn else { return }
        state = .searching
        let service = CBUUID(string: StickProtocol.serviceUUID)
        // A device already connected at the OS level never advertises again.
        if let known = central.retrieveConnectedPeripherals(withServices: [service]).first {
            Log.stick.notice("reusing the already-connected \(known.name ?? "device", privacy: .public)")
            connect(known)
            return
        }
        Log.stick.notice("scanning for a VoiceStick")
        central.scanForPeripherals(withServices: [
            service,
            CBUUID(string: StickProtocol.pairingAdUUID),
            CBUUID(string: StickProtocol.reconnectAdUUID),
        ], options: nil)
    }

    private func connect(_ p: CBPeripheral) {
        central?.stopScan()
        state = .connecting
        peripheral = p
        p.delegate = self
        central?.connect(p, options: nil)
    }

    // MARK: - RPC

    @discardableResult
    private func sendRPC(_ method: String,
                         params: [String: Any]? = nil,
                         timeout: TimeInterval = 3.0,
                         completion: (([String: Any]?) -> Void)? = nil) -> Bool {
        var payload: [String: Any] = ["method": method]
        let id: Int?
        if completion != nil {
            id = nextRPCID
            payload["id"] = nextRPCID
            nextRPCID += 1
        } else {
            id = nil
        }
        if let params { payload["params"] = params }

        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let rx = characteristics[StickProtocol.controlRXUUID.lowercased()],
              let peripheral
        else { return false }

        let maxWrite = peripheral.maximumWriteValueLength(for: .withResponse)
        let frames = StickProtocol.encodeControlFrames(json: json,
                                                       maximumWriteLength: maxWrite,
                                                       messageID: &messageID)
        guard !frames.isEmpty else { return false }

        if let id, let completion {
            pending[id] = completion
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, let waiting = self.pending.removeValue(forKey: id) else { return }
                Log.stick.error("RPC \(method, privacy: .public) timed out")
                waiting(nil)
            }
        }
        for frame in frames { peripheral.writeValue(frame, for: rx, type: .withResponse) }
        return true
    }

    private func handleControlJSON(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if let id = object["id"] as? Int, let completion = pending.removeValue(forKey: id) {
            if let error = object["error"] as? [String: Any] {
                let code = error["code"] as? String ?? "unknown"
                Log.stick.error("RPC \(id, privacy: .public) failed: \(code, privacy: .public)")
                completion(nil)
            } else {
                completion(object["result"] as? [String: Any] ?? [:])
            }
            return
        }

        if let event = object["event"] as? String, event == "battery.changed" {
            if let data = object["data"] as? [String: Any] { applyBattery(data) }
            return
        }

        if let event = object["event"] as? String, event == "stream.closed" {
            let data = object["data"] as? [String: Any]
            let reason = data?["reason"] as? String ?? "unknown"
            Log.stick.notice("stream closed: \(reason, privacy: .public)")
            // `UInt16(exactly:)` - a malformed id from the device would trap
            // the plain initialiser.
            guard let raw = data?["stream_id"] as? Int, let sid = UInt16(exactly: raw) else { return }
            if sid == inputStreamID {
                inputStreamID = nil
                startInputStream()
            } else if sid == audioStreamID {
                // The audio stream carries the microphone. Reopen it on its
                // own: the input stream is still up, so nothing else would.
                audioStreamID = nil
                startAudioStream()
            }
        }
    }

    private func applyBattery(_ data: [String: Any]) {
        guard let percent = data["percent"] as? Int, (0...100).contains(percent) else { return }
        let value = Battery(percent: percent,
                            charging: data["charging"] as? Bool ?? false,
                            usbPowered: data["usb_powered"] as? Bool ?? false)
        guard value != battery else { return }
        battery = value
        Log.stick.notice("battery \(percent, privacy: .public)% charging=\(value.charging, privacy: .public)")
        onBatteryChange?(value)
    }

    // MARK: - Device bring-up

    private func requestDeviceInfo() {
        guard !isRequestingDeviceInfo else { return }
        isRequestingDeviceInfo = true
        let written = sendRPC("device.get_info") { [weak self] result in
            guard let self else { return }
            self.isRequestingDeviceInfo = false
            guard let result else {
                self.restartBringUp("device.get_info went unanswered")
                return
            }
            self.buttons = (result["buttons"] as? [String]) ?? []
            self.firmwareVersion = result["firmware_version"] as? String
            if let streams = result["streams"] as? [String: Any],
               let audio = streams["audio_in"] as? [String: Any] {
                self.audioCapabilities = AudioCapabilities(
                    codecs: (audio["codecs"] as? [String]) ?? [],
                    sampleRates: (audio["sample_rates"] as? [Int]) ?? [],
                    channels: (audio["channels"] as? [Int]) ?? [],
                    frameMs: (audio["frame_ms"] as? [Int]) ?? [],
                    triggers: (audio["triggers"] as? [String]) ?? []
                )
            }
            if let b = result["battery"] as? [String: Any] { self.applyBattery(b) }
            let name = (result["hardware"] as? String) ?? self.peripheral?.name ?? "VoiceStick"
            Log.stick.notice("""
                device \(name, privacy: .public) fw=\(self.firmwareVersion ?? "?", privacy: .public) \
                buttons=\(self.buttons.joined(separator: ","), privacy: .public) \
                audio=\(String(describing: self.audioCapabilities), privacy: .public)
                """)
            self.state = .ready(deviceName: self.peripheral?.name ?? name)
            self.startInputStream()
        }
        if !written {
            isRequestingDeviceInfo = false
            restartBringUp("device.get_info could not be written")
        }
    }

    private func startInputStream() {
        guard !isOpeningInputStream else { return }
        isOpeningInputStream = true
        let written = sendRPC("stream.start", params: ["kind": "input"]) { [weak self] result in
            guard let self else { return }
            self.isOpeningInputStream = false
            guard let result, let raw = result["stream_id"] as? Int,
                  let sid = UInt16(exactly: raw) else {
                // Without the input stream there are no button events at all,
                // so the link is useless: start over rather than sit idle.
                self.restartBringUp("the input stream would not open")
                return
            }
            self.inputStreamID = sid
            // Streams are leased, so they stop unless renewed. Renew at a third
            // of the lease to survive one lost notification.
            let leaseMs = (result["lease_ms"] as? Int) ?? 15_000
            let period = max(2.0, Double(leaseMs) / 3000.0)
            self.renewTimer?.invalidate()
            self.renewTimer = Timer.scheduledTimer(withTimeInterval: period, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for sid in [self.inputStreamID, self.audioStreamID].compactMap({ $0 }) {
                        self.sendRPC("stream.renew", params: ["stream_id": Int(sid)])
                    }
                    // Watchdog: the button works without the audio stream, so
                    // a missing one is silent otherwise - the stick would
                    // trigger dictations that record nothing.
                    if self.audioStreamID == nil { self.startAudioStream() }
                }
            }
            Log.stick.notice("input stream \(sid, privacy: .public) up, renewing every \(period, privacy: .public)s")
            self.startAudioStream()
        }
        if !written {
            isOpeningInputStream = false
            restartBringUp("the input stream request could not be written")
        }
    }

    /// Opens the microphone stream in push-to-talk mode.
    ///
    /// The device gates capture itself: with `button_hold` it sends frames only
    /// while the primary button is down, flagging the first and last frame of
    /// each utterance. That keeps the press-to-first-sample path on the device
    /// instead of paying a BLE round trip on every press.
    private func startAudioStream() {
        guard audioStreamID == nil, !isOpeningAudioStream, peripheral != nil else { return }
        isOpeningAudioStream = true
        let caps = audioCapabilities
        let rate = caps?.sampleRates.first ?? Int(Constants.Audio.sampleRate)
        let frameMs = caps?.frameMs.first ?? 60
        let params: [String: Any] = [
            "kind": "audio_in",
            "format": ["codec": "opus", "sample_rate": rate, "channels": 1, "frame_ms": frameMs],
            "trigger": ["mode": "button_hold", "button": "primary"],
            "local_display_feedback": true,
        ]
        let written = sendRPC("stream.start", params: params) { [weak self] result in
            guard let self else { return }
            self.isOpeningAudioStream = false
            guard let result, let raw = result["stream_id"] as? Int,
                  let sid = UInt16(exactly: raw) else {
                // Left for the renew watchdog to retry: button events still
                // work, so tearing the link down would be the worse trade.
                Log.stick.error("could not open the microphone stream - retrying on the next renew")
                return
            }
            self.audioStreamID = sid
            Log.stick.notice("audio stream \(sid, privacy: .public) up at \(rate, privacy: .public) Hz, \(frameMs, privacy: .public) ms frames")
        }
        // Left to the renew watchdog, as with a refused open.
        if !written { isOpeningAudioStream = false }
    }

    private func handleInputFrame(_ frame: StickProtocol.InputFrame) {
        let previous = buttonsMask
        buttonsMask = frame.buttonsMask
        let changed = previous ^ frame.buttonsMask
        guard changed != 0 else { return }
        for bit in 0..<32 where changed & (1 << UInt32(bit)) != 0 {
            guard bit < buttons.count else { continue }
            let isDown = frame.buttonsMask & (1 << UInt32(bit)) != 0
            Log.stick.notice("button \(self.buttons[bit], privacy: .public) \(isDown ? "down" : "up", privacy: .public)")
            onButton?(buttons[bit], isDown)
        }
    }
}

// MARK: - CBCentralManagerDelegate

// `@preconcurrency` lets these main-actor methods satisfy the non-isolated
// delegate requirements. It is sound here because the central is created with
// `queue: .main`, so CoreBluetooth only ever calls back on the main thread;
// without it, every CBPeripheral argument reads as sent across isolation
// domains and warns under strict concurrency.
extension StickLink: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        Log.stick.notice("bluetooth state \(c.state.rawValue, privacy: .public)")
        switch c.state {
        case .poweredOn: scan()
        case .poweredOff: if isRunning { state = .bluetoothOff }
        case .unauthorized: if isRunning { state = .unauthorized }
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard peripheral == nil else { return }
        Log.stick.notice("found \(p.name ?? "unnamed", privacy: .public) at rssi \(rssi.intValue, privacy: .public)")
        connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        reassembler.reset()
        p.discoverServices([CBUUID(string: StickProtocol.serviceUUID)])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        Log.stick.error("connect failed: \(error?.localizedDescription ?? "unknown", privacy: .public)")
        peripheral = nil
        scan()
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral,
                        error: Error?) {
        Log.stick.notice("disconnected: \(error?.localizedDescription ?? "clean", privacy: .public)")
        renewTimer?.invalidate()
        renewTimer = nil
        // Report the release before anything else: a hold interrupted by a
        // disconnect still has to close its recording session, and it is worth
        // keeping whatever audio did arrive.
        releaseHeldButtons()
        peripheral = nil
        characteristics = [:]
        pending = [:]
        inputStreamID = nil
        audioStreamID = nil
        isRequestingDeviceInfo = false
        isOpeningInputStream = false
        isOpeningAudioStream = false
        // `scan()` no-ops while the feature is off, so an "Off" that dropped
        // this connection does not reconnect.
        scan()
    }
}

// MARK: - CBPeripheralDelegate

extension StickLink: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = p.services?.first(where: {
            $0.uuid == CBUUID(string: StickProtocol.serviceUUID)
        }) else {
            Log.stick.error("the VoiceStick service is not on this device")
            return
        }
        p.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        for c in service.characteristics ?? [] {
            characteristics[c.uuid.uuidString.lowercased()] = c
        }
        // Reading this forces the macOS bond; the device has to be in pairing
        // mode for the first read to succeed.
        if let authorized = characteristics[StickProtocol.authorizedUUID.lowercased()] {
            p.readValue(for: authorized)
        }
        for uuid in [StickProtocol.streamTXUUID, StickProtocol.controlTXUUID] {
            if let c = characteristics[uuid.lowercased()] { p.setNotifyValue(true, for: c) }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let error {
            Log.stick.error("read failed on \(c.uuid.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            // A failed bond read is the usual first-pairing failure: the
            // device has to be in pairing mode. Retry the sequence instead of
            // waiting in `.connecting` for a read that will not come.
            if c.uuid.uuidString.lowercased() == StickProtocol.authorizedUUID.lowercased() {
                restartBringUp("the bond read failed")
            }
            return
        }
        guard let data = c.value, !data.isEmpty else { return }
        switch c.uuid.uuidString.lowercased() {
        case StickProtocol.authorizedUUID.lowercased():
            Log.stick.notice("bonded, asking for device info")
            requestDeviceInfo()
        case StickProtocol.controlTXUUID.lowercased():
            if let json = reassembler.receive(data) { handleControlJSON(json) }
        case StickProtocol.streamTXUUID.lowercased():
            guard data.count >= 2 else { return }
            switch data[data.startIndex + 1] {
            case StickProtocol.typeInput:
                if let frame = StickProtocol.parseInputFrame(data) { handleInputFrame(frame) }
            case StickProtocol.typeAudioIn:
                if let frame = StickProtocol.parseAudioFrame(data) { onAudioFrame?(frame) }
            default:
                break
            }
        default:
            break
        }
    }
}
