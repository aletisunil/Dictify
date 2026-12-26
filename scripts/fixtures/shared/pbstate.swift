// Pasteboard helper for the clipboard-parking checks.
//
//   pbstate              prints what is on the general pasteboard:
//                          changeCount=<n> concealed=<yes|no> types=<...>
//                          text=<one line>
//   pbstate --save <f>   writes every item and type to <f>, so a run can put
//                        the user's own clipboard back afterwards
//   pbstate --load <f>   restores a file written by --save
import Cocoa

let pasteboard = NSPasteboard.general
let args = CommandLine.arguments

func snapshot() -> [[String: Data]] {
    (pasteboard.pasteboardItems ?? []).map { item in
        var byType: [String: Data] = [:]
        for type in item.types {
            if let data = item.data(forType: type) { byType[type.rawValue] = data }
        }
        return byType
    }.filter { !$0.isEmpty }
}

switch args.count > 2 ? args[1] : "" {
case "--save":
    let plist = try! PropertyListSerialization.data(fromPropertyList: snapshot(), format: .binary, options: 0)
    try! plist.write(to: URL(fileURLWithPath: args[2]))
    print("saved \(snapshot().count) item(s)")

case "--load":
    let data = try! Data(contentsOf: URL(fileURLWithPath: args[2]))
    let items = try! PropertyListSerialization.propertyList(from: data, options: [], format: nil) as! [[String: Data]]
    pasteboard.clearContents()
    if !items.isEmpty {
        pasteboard.writeObjects(items.map { byType in
            let item = NSPasteboardItem()
            for (type, bytes) in byType { item.setData(bytes, forType: NSPasteboard.PasteboardType(type)) }
            return item
        })
    }
    print("restored \(items.count) item(s)")

default:
    let types = (pasteboard.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) }
    let concealed = types.contains("org.nspasteboard.ConcealedType")
    let text = (pasteboard.string(forType: .string) ?? "")
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
    print("changeCount=\(pasteboard.changeCount) concealed=\(concealed ? "yes" : "no") types=\(types.joined(separator: ","))")
    print("text=\(text)")
}
