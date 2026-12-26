// Ends a process as soon as an app other than <name> is in front, and prints
// the name of that app. It waits for macOS to say so and does not poll, which
// would slow down the very thing that is measured.
//
// Usage: frontguard <name> <pid>      (runs until then, or until killed)
import Cocoa

let args = CommandLine.arguments
guard args.count == 3, let pid = pid_t(args[2]) else {
    FileHandle.standardError.write(Data("usage: frontguard <name> <pid>\n".utf8))
    exit(2)
}

func check(_ front: NSRunningApplication?) {
    guard let front, front.localizedName != args[1] else { return }
    kill(pid, SIGKILL)
    print(front.localizedName ?? "another app")
    exit(0)
}

let center = NSWorkspace.shared.notificationCenter
let observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
    check($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
}
check(NSWorkspace.shared.frontmostApplication)
RunLoop.main.run()
