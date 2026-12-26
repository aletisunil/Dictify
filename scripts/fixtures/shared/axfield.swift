// Prints the focused element of the frontmost app, as the paste verifier sees
// it: role, caret and character count. Used by the clipboard-parking checks
// to confirm a dictation really did land in a field (or really did not).
//
//   app=<bundle id> role=<role> chars=<n|-> caret=<n|-> text=<one line>
import Cocoa
import ApplicationServices

guard let front = NSWorkspace.shared.frontmostApplication else { exit(2) }
let app = AXUIElementCreateApplication(front.processIdentifier)
AXUIElementSetMessagingTimeout(app, 0.2)

func copyAttr(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value
}

var line = "app=\(front.bundleIdentifier ?? "?")"
guard let focused = copyAttr(app, kAXFocusedUIElementAttribute as String),
      CFGetTypeID(focused) == AXUIElementGetTypeID() else {
    print(line + " role=none chars=- caret=- text=")
    exit(0)
}
let element = focused as! AXUIElement
AXUIElementSetMessagingTimeout(element, 0.2)
line += " role=\(copyAttr(element, kAXRoleAttribute as String) as? String ?? "none")"
line += " chars=\((copyAttr(element, kAXNumberOfCharactersAttribute as String) as? Int).map(String.init) ?? "-")"
var caret = "-"
if let value = copyAttr(element, kAXSelectedTextRangeAttribute as String), CFGetTypeID(value) == AXValueGetTypeID() {
    var range = CFRange()
    if AXValueGetValue(value as! AXValue, .cfRange, &range) { caret = "\(range.location)" }
}
line += " caret=\(caret)"
let text = (copyAttr(element, kAXValueAttribute as String) as? String ?? "")
    .replacingOccurrences(of: "\n", with: " ")
print(line + " text=\(text)")
