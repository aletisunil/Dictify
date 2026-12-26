// Reads and drives another app's interface through the accessibility tree.
//
//   axui dock <app>              "yes" when the Dock shows a running tile for it
//   axui front                   owner of the frontmost normal window
//   axui windows <app>           number of windows
//   axui windowid <app>          window number, for screencapture -l
//   axui close <app>             presses the red close button of its window
//   axui menu <app> <item>       picks an item from its menu bar icon's menu
//   axui sidebar <app>           sidebar texts, one per line
//   axui select <app> <row>      selects a sidebar row
//   axui switch <app> <label>    prints 0 or 1, the state of a switch
//   axui press <app> <label>     presses a switch
//   axui texts <app>             every text in the window, one per line
//   axui button <app> <label>    presses a button
//   axui enabled <app> <label>   "yes" when the button can be pressed
//   axui selected <app>          the selected options, one per line
//   axui fill <app> <text>       types <text> into the window's text field
//   axui value <app>             text of the window's text area
//   axui frame <app>             x y width height of the window
//
// Exits 1 when the thing asked for is not there.
import AppKit
import ApplicationServices

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
}
func elements(_ e: AXUIElement, _ name: String) -> [AXUIElement] { attr(e, name) as? [AXUIElement] ?? [] }
func children(_ e: AXUIElement) -> [AXUIElement] { elements(e, kAXChildrenAttribute) }
func text(_ e: AXUIElement, _ name: String) -> String { attr(e, name) as? String ?? "" }
func role(_ e: AXUIElement) -> String { text(e, kAXRoleAttribute) }
func descendants(_ e: AXUIElement) -> [AXUIElement] { children(e).flatMap { [$0] + descendants($0) } }
func fail(_ message: String) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }

func app(_ name: String) -> AXUIElement {
    guard let running = NSWorkspace.shared.runningApplications.first(where: {
        $0.localizedName == name || $0.executableURL?.lastPathComponent == name
    }) else { fail("\(name) is not running") }
    let element = AXUIElementCreateApplication(running.processIdentifier)
    AXUIElementSetMessagingTimeout(element, 5)
    return element
}
func window(_ name: String) -> AXUIElement {
    guard let w = elements(app(name), kAXWindowsAttribute).first(where: { text($0, kAXSubroleAttribute) == kAXStandardWindowSubrole })
    else { fail("\(name) has no window") }
    return w
}
func outline(_ name: String) -> AXUIElement {
    guard let o = descendants(window(name)).first(where: { role($0) == kAXOutlineRole }) else { fail("no sidebar") }
    return o
}
func texts(_ e: AXUIElement) -> [String] {
    descendants(e).filter { role($0) == kAXStaticTextRole }.map { text($0, kAXValueAttribute) }.filter { !$0.isEmpty }
}
func toggle(_ name: String, _ label: String) -> AXUIElement {
    let found = descendants(window(name)).first { element in
        guard role(element) == kAXCheckBoxRole else { return false }
        if [kAXTitleAttribute, kAXDescriptionAttribute].contains(where: { text(element, $0) == label }) { return true }
        guard let title = attr(element, kAXTitleUIElementAttribute) else { return false }
        return text(title as! AXUIElement, kAXValueAttribute) == label
    }
    guard let found else { fail("no switch \"\(label)\"") }
    return found
}

func label(_ e: AXUIElement) -> String { text(e, kAXTitleAttribute).isEmpty ? text(e, kAXDescriptionAttribute) : text(e, kAXTitleAttribute) }
func buttons(_ name: String) -> [AXUIElement] {
    descendants(window(name)).filter { [kAXButtonRole, kAXRadioButtonRole].contains(role($0)) }
}
/// An option's name starts with its title and goes on with the line below it.
func button(_ name: String, _ title: String) -> AXUIElement {
    let all = buttons(name)
    guard let found = all.first(where: { label($0) == title }) ?? all.first(where: { label($0).hasPrefix(title + ",") })
    else { fail("no button \"\(title)\" among: \(all.map(label).joined(separator: " | "))") }
    return found
}
func field(_ name: String, _ kind: String) -> AXUIElement {
    guard let found = descendants(window(name)).first(where: { role($0) == kind }) else { fail("no \(kind)") }
    return found
}

let args = CommandLine.arguments
guard args.count > 1 else { fail("usage: see axui.swift") }
switch args[1] {
case "dock":
    let tiles = children(app("Dock")).flatMap(children)
    let shown = tiles.contains { text($0, kAXTitleAttribute) == args[2] && attr($0, "AXIsApplicationRunning") as? Bool == true }
    print(shown ? "yes" : "no")
case "front":
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    print(list.first { $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowOwnerName as String] as? String ?? "none")
case "windowid":
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    guard let id = list.first(where: { $0[kCGWindowLayer as String] as? Int == 0 && $0[kCGWindowOwnerName as String] as? String == args[2] })?[kCGWindowNumber as String]
    else { fail("no window on screen") }
    print(id)
case "windows":
    print(elements(app(args[2]), kAXWindowsAttribute).filter { text($0, kAXSubroleAttribute) == kAXStandardWindowSubrole }.count)
case "close":
    guard let button = attr(window(args[2]), kAXCloseButtonAttribute) else { fail("no close button") }
    AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
case "menu":
    guard let bar = attr(app(args[2]), kAXExtrasMenuBarAttribute), let icon = children(bar as! AXUIElement).first
    else { fail("no menu bar icon") }
    guard let item = descendants(icon).first(where: { text($0, kAXTitleAttribute) == args[3] }) else { fail("no menu item \(args[3])") }
    AXUIElementPerformAction(item, kAXPressAction as CFString)
case "sidebar":
    texts(outline(args[2])).forEach { print($0) }
case "select":
    let sidebar = outline(args[2])
    guard let row = elements(sidebar, kAXRowsAttribute).first(where: { texts($0).contains(args[3]) }) else { fail("no row \(args[3])") }
    AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
case "switch":
    print((attr(toggle(args[2], args[3]), kAXValueAttribute) as? NSNumber)?.intValue ?? -1)
case "press":
    AXUIElementPerformAction(toggle(args[2], args[3]), kAXPressAction as CFString)
case "texts":
    texts(window(args[2])).forEach { print($0) }
case "button":
    let target = button(args[2], args[3])
    guard attr(target, kAXEnabledAttribute) as? Bool == true else { fail("\(args[3]) is disabled") }
    AXUIElementPerformAction(target, kAXPressAction as CFString)
case "enabled":
    print(attr(button(args[2], args[3]), kAXEnabledAttribute) as? Bool == true ? "yes" : "no")
case "selected":
    buttons(args[2]).filter { attr($0, kAXSelectedAttribute) as? Bool == true || (attr($0, kAXValueAttribute) as? NSNumber)?.intValue == 1 }
        .forEach { print(label($0)) }
case "fill":
    let target = field(args[2], kAXTextFieldRole)
    AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, args[3] as CFString)
case "value":
    print(text(field(args[2], kAXTextAreaRole), kAXValueAttribute))
case "frame":
    var origin = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(attr(window(args[2]), kAXPositionAttribute) as! AXValue, .cgPoint, &origin)
    AXValueGetValue(attr(window(args[2]), kAXSizeAttribute) as! AXValue, .cgSize, &size)
    print(Int(origin.x), Int(origin.y), Int(size.width), Int(size.height))
default:
    fail("unknown command \(args[1])")
}
