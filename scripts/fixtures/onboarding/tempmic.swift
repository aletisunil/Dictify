// A microphone that can be disconnected: an aggregate device around another
// input, which is gone as soon as this program ends.
//
// With a third device, SIGUSR1 adds that one to the microphone. Its channel count
// changes, which an app that records from it gets as a configuration change. The
// time of the change is printed.
//
// Usage: tempmic <uid of the new device> <uid of an existing input> [<uid to add>]
import CoreAudio
import Foundation

let args = CommandLine.arguments
let description: [String: Any] = [
    kAudioAggregateDeviceNameKey: "Dictify Test Microphone",
    kAudioAggregateDeviceUIDKey: args[1],
    kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: args[2]]],
]
var device = AudioObjectID(0)
guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &device) == noErr else { exit(1) }
signal(SIGTERM, SIG_IGN)
let end = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
end.setEventHandler { AudioHardwareDestroyAggregateDevice(device); exit(0) }
end.resume()
signal(SIGUSR1, SIG_IGN)
let change = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
change.setEventHandler {
    guard args.count > 3 else { return }
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioAggregateDevicePropertyFullSubDeviceList, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var list = [args[2], args[3]] as CFArray
    let status = withUnsafeMutablePointer(to: &list) {
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
    }
    let clock = DateFormatter()
    clock.locale = Locale(identifier: "en_US_POSIX")
    clock.dateFormat = "HH:mm:ss.SSS"
    print(status == noErr ? "changed \(clock.string(from: Date()))" : "not changed: \(status)")
    fflush(stdout)
}
change.resume()
print("ready")
fflush(stdout)
dispatchMain()
