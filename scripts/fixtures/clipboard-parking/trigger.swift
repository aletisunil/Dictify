// Holds the middle mouse button for a given duration, which is how a
// dictation is started without a human key press: KeyMonitor watches
// .otherMouseDown/.otherMouseUp with buttonNumber == 2 through
// NSEvent.addGlobalMonitorForEvents, and that monitor does see synthetic
// CGEvents posted to .cghidEventTap (synthetic `fn` presses are not usable).
// Needs `middleMouseEnabled` on, which is the default.
//
// Usage: trigger <hold-seconds>
import Cocoa

let hold = Double(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "4") ?? 4
let at = CGEvent(source: nil)?.location ?? .zero

func post(_ type: CGEventType) {
    guard let event = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState),
                              mouseType: type,
                              mouseCursorPosition: at,
                              mouseButton: .center) else {
        FileHandle.standardError.write("could not make \(type.rawValue)\n".data(using: .utf8)!)
        exit(1)
    }
    event.setIntegerValueField(.mouseEventButtonNumber, value: 2)
    event.post(tap: .cghidEventTap)
}

post(.otherMouseDown)
Thread.sleep(forTimeInterval: hold)
post(.otherMouseUp)
