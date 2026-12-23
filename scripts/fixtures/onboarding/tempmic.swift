// A microphone that can be disconnected: an aggregate device around another
// input, which is gone as soon as this program ends.
//
// Usage: tempmic <uid of the new device> <uid of an existing input>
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
print("ready")
fflush(stdout)
dispatchMain()
