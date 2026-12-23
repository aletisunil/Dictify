// Lists the input devices, one per line: uid, name, transport, "default" or "-",
// separated by tabs. Used by scripts/verify-silent-microphone.sh.
import CoreAudio
import Foundation

func data<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }
    return status == noErr ? value : nil
}

func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    (data(object, selector, nil as Unmanaged<CFString>?) ?? nil)?.takeRetainedValue() as String? ?? ""
}

func hasInput(_ device: AudioObjectID) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
}

let system = AudioObjectID(kAudioObjectSystemObject)
var address = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)
var size: UInt32 = 0
AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices)
let defaultInput = data(system, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))

for device in devices where hasInput(device) {
    let transport: String
    switch data(device, kAudioDevicePropertyTransportType, UInt32(0)) {
    case kAudioDeviceTransportTypeBuiltIn: transport = "builtin"
    case kAudioDeviceTransportTypeUSB: transport = "usb"
    default: transport = "other"
    }
    print([string(device, kAudioDevicePropertyDeviceUID), string(device, kAudioObjectPropertyName),
           transport, device == defaultInput ? "default" : "-"].joined(separator: "\t"))
}
