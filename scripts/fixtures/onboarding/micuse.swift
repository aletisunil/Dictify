// Prints "yes" while the app records from any microphone, else "no".
//
// Usage: micuse <executable name>
import AppKit
import CoreAudio

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}
func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
    var value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size), at = address(selector)
    return AudioObjectGetPropertyData(object, &at, 0, nil, &size, &value) == noErr ? value : 0
}

let name = CommandLine.arguments[1]
let pids = Set(NSWorkspace.shared.runningApplications
    .filter { $0.executableURL?.lastPathComponent == name }.map { UInt32($0.processIdentifier) })
var at = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
let system = AudioObjectID(kAudioObjectSystemObject)
AudioObjectGetPropertyDataSize(system, &at, 0, nil, &size)
var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
AudioObjectGetPropertyData(system, &at, 0, nil, &size, &processes)
let records = processes.contains { pids.contains(number($0, kAudioProcessPropertyPID)) && number($0, kAudioProcessPropertyIsRunningInput) != 0 }
print(records ? "yes" : "no")
