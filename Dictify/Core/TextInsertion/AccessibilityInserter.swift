import Cocoa
import ApplicationServices
import Carbon
import os

/// Inserts text at the caret of the focused element through Accessibility.
///
/// Every call here is synchronous IPC into the target app, and an app that is
/// busy answers none. So all of it runs on a private queue under a messaging
/// timeout: on the main thread, a hung target took the hotkey down with it.
/// Dictify's own windows are the exception. There, macOS runs the call on the
/// thread that makes it, and AppKit ends the app when that is not the main one.
final class AccessibilityInserter: @unchecked Sendable {
    struct InsertionResult: Sendable {
        let inserted: Bool
        /// The text may be in, and nothing can tell: the field shows no value
        /// and no caret, or the app stopped answering while it was asked.
        /// Pasting it as well could insert it twice, so the caller parks it
        /// instead.
        var unconfirmed = false
        let diagnostics: Diagnostics
    }

    struct Diagnostics: Sendable {
        var frontmostBundleID: String
        var role: String?
        var subrole: String?
        var protectedContent: Bool?
        var secureEventInputEnabled = false

        var isSecureOrProtected: Bool {
            secureEventInputEnabled
                || protectedContent == true
                || subrole == (kAXSecureTextFieldSubrole as String)
        }
    }

    private static let callTimeout: Float = 1
    /// How long an app that stopped answering while it was asked to insert
    /// gets to come back. The same time macOS itself waits by default.
    private static let hangLimit: TimeInterval = 6
    private static let hangPoll: TimeInterval = 0.2
    /// Apps commit an insertion a moment after they have answered.
    private static let commitDelay: TimeInterval = 0.05

    private let queue = DispatchQueue(label: "com.dictify.accessibility-insert", qos: .userInitiated)
    /// Apps that said the text was inserted and dropped it, as web
    /// pages in most browsers do. They are not asked again for as long as they
    /// run: each try costs the user the time to find out.
    private let refusingApps = OSAllocatedUnfairLock(initialState: Set<pid_t>())

    func insert(_ text: String) async -> InsertionResult {
        let (bundleID, ownResult) = await MainActor.run {
            let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let isOwnWindow = NSApp.keyWindow != nil
            return (bundleID, isOwnWindow ? insertNow(text, frontmostBundleID: bundleID) : nil)
        }
        if let ownResult { return ownResult }
        return await AXAccess.run(on: queue) { [self] in insertNow(text, frontmostBundleID: bundleID) }
    }

    /// On `queue`, or on the main thread for Dictify's own windows.
    private func insertNow(_ text: String, frontmostBundleID bundleID: String?) -> InsertionResult {
        var diagnostics = Diagnostics(frontmostBundleID: bundleID ?? "unknown")
        diagnostics.secureEventInputEnabled = IsSecureEventInputEnabled()

        // Apps known to break AX insertion (Slack/Discord/Notion/WhatsApp) —
        // skip straight to clipboard without wasting a verification round-trip.
        if ClipboardPaster.shouldSkipAccessibilityFor(bundleID: bundleID) {
            return InsertionResult(inserted: false, diagnostics: diagnostics)
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedElement: CFTypeRef?

        let result = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedElement
        )

        guard result == .success,
              let focusedElement,
              CFGetTypeID(focusedElement) == AXUIElementGetTypeID() else {
            return InsertionResult(inserted: false, diagnostics: diagnostics)
        }

        let axElement = focusedElement as! AXUIElement
        var owner: pid_t = 0
        AXUIElementGetPid(axElement, &owner)
        // Dictify came to the front only now. A ⌘V does it without a call.
        guard owner != getpid() || Thread.isMainThread else {
            return InsertionResult(inserted: false, diagnostics: diagnostics)
        }
        AXUIElementSetMessagingTimeout(axElement, Self.callTimeout)
        var role: CFTypeRef?
        // An app that does not answer now would only hold up the text. A ⌘V
        // waits in its queue until it is ready.
        guard AXUIElementCopyAttributeValue(axElement, kAXRoleAttribute as CFString, &role) != .cannotComplete else {
            return InsertionResult(inserted: false, diagnostics: diagnostics)
        }
        diagnostics.role = role as? String
        diagnostics.subrole = AXAccess.copy(axElement, kAXSubroleAttribute as CFString) as? String
        diagnostics.protectedContent = AXAccess.copy(
            axElement, NSAccessibility.Attribute.containsProtectedContent.rawValue as CFString
        ) as? Bool

        // Never inject into password / secure fields.
        if diagnostics.isSecureOrProtected {
            return InsertionResult(inserted: false, diagnostics: diagnostics)
        }

        if refusingApps.withLock({ $0.contains(owner) }) {
            return InsertionResult(inserted: false, diagnostics: diagnostics)
        }

        let before = Self.textSnapshot(axElement)

        // Try selected text replacement first (inserts at cursor without replacing all)
        let selectedText = Self.set(text, as: kAXSelectedTextAttribute as CFString, of: axElement, before: before)
        if let verification = selectedText.verification {
            if verification == .notCommitted, selectedText.error == .success { refusingApps.withLock { _ = $0.insert(owner) } }
            return Self.finish(verification, path: "selected text", element: axElement, diagnostics: diagnostics)
        }

        // Setting kAXValueAttribute replaces the field's ENTIRE contents, so it
        // is only safe when the field is currently empty (replacement ==
        // insertion). A non-empty or unreadable field falls through to clipboard
        // paste, which inserts at the caret instead of risking replacement of
        // contents we could not inspect.
        // Also restricted to known text roles to avoid crashing non-standard
        // elements (Electron, CEF, etc.)
        if before.value?.isEmpty == true,
           let role = diagnostics.role,
           Self.textRoles.contains(role) {
            let value = Self.set(text, as: kAXValueAttribute as CFString, of: axElement, before: before)
            if let verification = value.verification {
                if verification == .notCommitted, value.error == .success { refusingApps.withLock { _ = $0.insert(owner) } }
                return Self.finish(verification, path: "value", element: axElement, diagnostics: diagnostics)
            }
        }

        return InsertionResult(inserted: false, diagnostics: diagnostics)
    }

    private static let textRoles = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
        "AXSearchField",
        "AXWebArea"
    ]

    /// Sets the text and looks whether it went in. No verification means that
    /// the element does not take the attribute, and nothing was inserted.
    private static func set(
        _ text: String, as attribute: CFString, of element: AXUIElement, before: TextSnapshot
    ) -> (error: AXError, verification: Verification?) {
        let result = AXUIElementSetAttributeValue(element, attribute, text as CFTypeRef)
        switch result {
        case .success:
            Thread.sleep(forTimeInterval: commitDelay)
            return (result, verifyInsertion(text, before: before, element: element))
        case .cannotComplete:
            // No answer in time. The request still waits in the app, which
            // may insert the text once it is free again: a paste now could
            // make it two. An app that answers again has dealt with it.
            Log.ui.error("Accessibility insert not answered - waiting for the app")
            guard waitForAnswer(from: element), before.value != nil || before.selectedRange != nil else {
                return (result, .unconfirmed)
            }
            Thread.sleep(forTimeInterval: commitDelay)
            return (result, verifyInsertion(text, before: before, element: element))
        default:
            return (result, nil)
        }
    }

    /// True once the app answers, false when it did not within `hangLimit`.
    private static func waitForAnswer(from element: AXUIElement) -> Bool {
        let deadline = Date().addingTimeInterval(hangLimit)
        while Date() < deadline {
            var role: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) != .cannotComplete { return true }
            Thread.sleep(forTimeInterval: hangPoll)
        }
        return false
    }

    private static func finish(
        _ verification: Verification, path: String, element: AXUIElement, diagnostics: Diagnostics
    ) -> InsertionResult {
        guard verification != .notCommitted else { return InsertionResult(inserted: false, diagnostics: diagnostics) }
        logInsert(verification, path: path, element: element, diagnostics: diagnostics)
        return InsertionResult(inserted: true, unconfirmed: verification == .unconfirmed, diagnostics: diagnostics)
    }

    static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    /// Post a VoiceOver-friendly announcement. Silent when VO is off.
    @MainActor
    static func announceInsertionSuccess() {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: "Text inserted",
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    private struct TextSnapshot {
        let value: String?
        let selectedRange: CFRange?
    }

    private enum Verification: String {
        /// The caret moved past the text, or the value changed.
        case committed
        /// The value or caret can be read and shows no change.
        case notCommitted
        /// The element exposes neither value nor caret, so nothing can tell.
        case unconfirmed
    }

    /// The focused element is read system-wide, so it can belong to an app
    /// other than the frontmost one; the log names both.
    private static func logInsert(_ verification: Verification, path: String, element: AXUIElement, diagnostics: Diagnostics) {
        var pid: pid_t = 0
        let owner = AXUIElementGetPid(element, &pid) == .success
            ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
            : "unknown"
        let target = "\(diagnostics.role ?? "no role") in \(owner), front \(diagnostics.frontmostBundleID)"
        if verification == .unconfirmed {
            Log.ui.error("Accessibility insert unconfirmed via \(path, privacy: .public) - nothing shows whether the text went in (\(target, privacy: .public))")
        } else {
            Log.ui.notice("Accessibility insert landed via \(path, privacy: .public) (\(target, privacy: .public))")
        }
    }

    private static func textSnapshot(_ element: AXUIElement) -> TextSnapshot {
        TextSnapshot(
            value: AXAccess.copy(element, kAXValueAttribute as CFString) as? String,
            selectedRange: AXAccess.selectedRange(element)
        )
    }

    private static func verifyInsertion(_ text: String, before: TextSnapshot, element: AXUIElement) -> Verification {
        let after = textSnapshot(element)
        let insertedLength = text.utf16.count

        if let beforeRange = before.selectedRange, let afterRange = after.selectedRange {
            let expectedLocation = beforeRange.location + insertedLength
            if afterRange.location == expectedLocation && afterRange.length == 0 {
                return .committed
            }
        }

        if let beforeValue = before.value, let afterValue = after.value, beforeValue != afterValue {
            return .committed
        }

        if before.selectedRange != nil || before.value != nil || after.selectedRange != nil || after.value != nil {
            return .notCommitted
        }

        return .unconfirmed
    }
}
