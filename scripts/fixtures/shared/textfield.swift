// A window with one focused, empty place for text, where a dictation is
// inserted. The harness reads what landed with axfield.
//
//   field    a plain one-line text field (the default)
//   area     a text area, as in a document
//   secure   a password field, which Dictify never inserts into
//
// The window sits at a fixed place near the top left of the main screen, away
// from where alerts come up, so a harness can middle-click on the text itself:
// global point (270, 172), top-left origin.
//
// Usage: textfield [field|area|secure]      (runs until killed)
import Cocoa

let kind = CommandLine.arguments.dropFirst().first ?? "field"

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Dictify test: \(kind)"
        let input = makeInput()
        window.contentView?.addSubview(input.view)
        if let screen = NSScreen.screens.first {
            window.setFrameTopLeftPoint(NSPoint(x: 60, y: screen.frame.maxY - 80))
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(input.responder)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeInput() -> (view: NSView, responder: NSResponder) {
        if kind == "area" {
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = NSRect(x: 20, y: 12, width: 380, height: 96)
            return (scroll, scroll.documentView!)
        }
        let field = kind == "secure" ? NSSecureTextField() : NSTextField()
        field.frame = NSRect(x: 20, y: 44, width: 380, height: 24)
        field.placeholderString = kind == "secure" ? "Password" : "Dictate here"
        return (field, field)
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
