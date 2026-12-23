// A window with one focused plain text field, the place a dictation is
// inserted. The harness reads what landed with --print, or with axfield.
//
// The window sits at a fixed place near the top left of the main screen, so a
// harness can middle-click on the field itself: global point (270, 172),
// top-left origin.
//
// Usage: textfield      (runs until killed)
import Cocoa

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Dictify text field"
        let field = NSTextField(frame: NSRect(x: 20, y: 44, width: 380, height: 24))
        field.placeholderString = "Dictate here"
        window.contentView?.addSubview(field)
        if let screen = NSScreen.screens.first {
            window.setFrameTopLeftPoint(NSPoint(x: 60, y: screen.frame.maxY - 80))
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
        NSApp.activate(ignoringOtherApps: true)
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
