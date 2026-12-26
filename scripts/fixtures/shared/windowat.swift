// Prints the owner and title of the topmost window at a global point
// (top-left origin), the window a click there goes to. System overlays at
// layer 20 and up (the Dock's and Notification Center's screen-sized windows)
// let clicks through and are skipped.
//
// Usage: windowat <x> <y>
import Cocoa

let args = CommandLine.arguments
guard args.count > 2, let x = Double(args[1]), let y = Double(args[2]) else { exit(2) }
let point = CGPoint(x: x, y: y)
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for info in list {
    guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
          let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
          rect.contains(point),
          (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
          let layer = info[kCGWindowLayer as String] as? Int, layer < 20 else { continue }
    let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
    let title = info[kCGWindowName as String] as? String ?? ""
    print("\(owner) layer=\(layer) title=\(title)")
    exit(0)
}
print("none")
