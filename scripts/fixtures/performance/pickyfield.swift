// A window with a text area that takes a paste, but does not take text that is
// set through Accessibility, which is what Dictify tries first.
//
//   refuse   says the text was set, and drops it (Chrome, Claude, Dia)
//   hang     does not answer for <seconds>, as an app that is busy, then takes it
//
// Writes one line to standard output for each thing that happens, with the time
// it happened in the format of the app's log:
//   2026-12-26 03:00:00.123 asked     Accessibility was asked to set the text
//   2026-12-26 03:00:00.234 pasted    a ⌘V arrived
//
// Same place on the screen as shared/textfield.
//
// Usage: pickyfield refuse | hang <seconds>      (runs until killed)
import Cocoa

let args = CommandLine.arguments
let hang = args.count > 2 && args[1] == "hang" ? Double(args[2]) ?? 0 : 0

let clock = DateFormatter()
clock.locale = Locale(identifier: "en_US_POSIX")
clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
func report(_ event: String) {
    FileHandle.standardOutput.write(Data("\(clock.string(from: Date())) \(event)\n".utf8))
}

final class PickyTextView: NSTextView {
    override func setAccessibilitySelectedText(_ text: String?) {
        report("asked")
        guard hang > 0 else { return }
        Thread.sleep(forTimeInterval: hang)
        super.setAccessibilitySelectedText(text)
    }

    override func paste(_ sender: Any?) {
        report("pasted")
        super.paste(sender)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // ⌘V reaches a text view through the Edit menu.
        let menu = NSMenu(), item = NSMenuItem(), edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        item.submenu = edit
        menu.addItem(NSMenuItem())
        menu.addItem(item)
        NSApp.mainMenu = menu

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Dictify test: \(args.count > 1 ? args[1] : "refuse")"
        let text = PickyTextView(frame: NSRect(x: 20, y: 12, width: 380, height: 96))
        window.contentView?.addSubview(text)
        if let screen = NSScreen.screens.first {
            window.setFrameTopLeftPoint(NSPoint(x: 60, y: screen.frame.maxY - 80))
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(text)
        NSApp.activate(ignoringOtherApps: true)
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
