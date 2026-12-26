// Holds the middle mouse button for a given duration, which is how a
// dictation is started without a human key press: KeyMonitor watches
// .otherMouseDown/.otherMouseUp with buttonNumber == 2 through
// NSEvent.addGlobalMonitorForEvents, and that monitor does see synthetic
// CGEvents posted to .cghidEventTap (synthetic `fn` presses are not usable).
// Needs `middleMouseEnabled` on, which is the default.
//
// The monitor is passive, so the click also reaches whatever is under the
// pointer, as a real middle click does. On a web page, Chrome moves focus to
// what was clicked: a click beside a text area takes its focus away. Pass a
// point on the field to click where a user dictating into it would.
//
// With a tap length, a second press of that length follows 20 ms after the hold,
// closer than a second process could start: an accidental tap right after a
// dictation.
//
// With "-" for the hold, the button stays down until standard input closes, so
// a harness can hold it for exactly as long as something else takes. It is let
// go after two minutes in any case.
//
// Usage: trigger <hold-seconds|-> [<x> <y> [<tap-seconds>]]
//        (global points, top-left origin)
import Cocoa

let args = CommandLine.arguments
let holdsUntilInputCloses = args.count > 1 && args[1] == "-"
let hold = Double(args.count > 1 ? args[1] : "4") ?? 4
let at: CGPoint = args.count > 3
    ? CGPoint(x: Double(args[2]) ?? 0, y: Double(args[3]) ?? 0)
    : CGEvent(source: nil)?.location ?? .zero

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
if holdsUntilInputCloses {
    let closed = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        _ = FileHandle.standardInput.readDataToEndOfFile()
        closed.signal()
    }
    _ = closed.wait(timeout: .now() + 120)
} else {
    Thread.sleep(forTimeInterval: hold)
}
post(.otherMouseUp)
if args.count > 4, let tap = Double(args[4]) {
    Thread.sleep(forTimeInterval: 0.02)
    post(.otherMouseDown)
    Thread.sleep(forTimeInterval: tap)
    post(.otherMouseUp)
}
