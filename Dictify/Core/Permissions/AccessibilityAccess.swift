import ApplicationServices
import Foundation

/// The permission to notice the key and to type in any app.
///
/// macOS 27.3 split it. An app can now be allowed to control only some apps,
/// and `AXIsProcessTrusted` says yes to that too. Dictify types wherever the
/// cursor is, so it asks for, and checks, access to all of them.
enum AccessibilityAccess {
    static var isGranted: Bool {
        AXIsProcessTrustedWithOptions(allApplications as CFDictionary)
    }

    /// Allowed to control some apps, but not all. Dictify would work in those
    /// and fail in the others.
    static var isLimited: Bool { AXIsProcessTrusted() && !isGranted }

    /// Since macOS 27.3 the user adds an app to the list with the "+" button,
    /// instead of turning on a switch. The button offers the apps that asked.
    static var isAddedByUser: Bool { !allApplications.isEmpty }

    /// Asks macOS. It shows an alert, and since 27.3 it shows nothing, but
    /// offers Dictify behind the "+" button.
    static func request() {
        var options: [String: Any] = allApplications
        options["AXTrustedCheckOptionPrompt"] = true
        AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// What System Settings calls the page in Privacy & Security.
    static let pageName: String = {
        if #available(macOS 27.3, *) { return "System & App Protection Override" }
        if #available(macOS 27.0, *) { return "Device Control and Data Access" }
        return "Accessibility"
    }()

    /// Limits a check to "all applications". Empty before macOS 27.3, which
    /// does not make the difference.
    private static let allApplications: [String: String] = {
        guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let everything = constant("kAXTrustedCheckTargetAllApplications") else { return [:] }
        return [key: everything]
    }()

    /// Looked up at run time, so that Dictify also builds with an SDK older
    /// than macOS 27.3, as the release workflow may have.
    private static func constant(_ name: String) -> String? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return symbol.assumingMemoryBound(to: CFString.self).pointee as String
    }
}
