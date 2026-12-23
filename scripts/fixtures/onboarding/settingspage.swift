// Reads the page that System Settings shows. Changes nothing.
//
// Usage: settingspage title          name of the page
//        settingspage offers <app>   "yes" when the "+" menu below the list, or
//                                    the list itself, has the app
import AppKit

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return value
}
func all(_ element: AXUIElement) -> [AXUIElement] {
    [element] + ((attribute(element, "AXChildren") as? [AXUIElement]) ?? []).flatMap(all)
}
func name(_ element: AXUIElement) -> String {
    ["AXTitle", "AXDescription", "AXValue"].compactMap { attribute(element, $0) as? String }.first { !$0.isEmpty } ?? ""
}

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first else {
    print("System Settings is not open"); exit(1)
}
let settings = AXUIElementCreateApplication(app.processIdentifier)
guard let window = (attribute(settings, "AXWindows") as? [AXUIElement])?.first else { print("no window"); exit(1) }

if CommandLine.arguments[1] == "title" {
    print(name(window))
} else {
    let wanted = CommandLine.arguments[2]
    let found = { all(settings).contains { [wanted, wanted + ".app"].contains(name($0)) } }
    if found() { print("yes"); exit(0) }
    guard let add = all(window).first(where: { ["add", "+"].contains(name($0).lowercased()) }) else { print("no"); exit(0) }
    AXUIElementPerformAction(add, "AXPress" as CFString)
    Thread.sleep(forTimeInterval: 1)
    print(found() ? "yes" : "no")
    let menu = all(settings).first { attribute($0, "AXRole") as? String == "AXMenu" && all($0).contains { name($0).hasPrefix("Choose App") } }
    if let menu { AXUIElementPerformAction(menu, "AXCancel" as CFString) }
}
