import AppKit
import ApplicationServices
import Foundation

/// Checks whether the ⌘V Dictify posted actually put the dictation into the
/// focused field, so a dictation that went nowhere can be parked on the
/// clipboard instead of vanishing when the pasteboard is restored.
///
/// Reads the caret and the character count only - never the field's text.
/// Both are one cheap AX attribute each, so polling a large document costs
/// the same as polling a search box, and nothing a field holds is copied out.
///
/// Two things decide the verdict: whether anything moved in the focused
/// element, and whether this app's focus can be trusted at all. Chromium
/// browsers and Electron apps expose their page tree only to a client that
/// asks for it, so there a non-editable (or missing) focused element says
/// nothing - a ⌘V into Slack or Obsidian works perfectly while AX shows
/// nothing at all. For a native app the focused element is the truth: if what
/// has focus is a file list, a ⌘V cannot have inserted text into it.
///
/// Every AX call is synchronous IPC into the target app, so all of it runs on
/// a private queue under a messaging timeout; a hung target costs a verdict of
/// `unknown`, never a late dictation.
enum PasteVerifier {
    enum Verdict: String {
        /// Something moved in the field: the text went in.
        case landed
        /// Nothing took the text. It is lost unless it is parked.
        case missed
        /// Cannot be told from here. Treated like `landed`, because the apps
        /// that expose nothing are also the ones where the paste works.
        case unknown
    }

    /// What the focused element looked like before the ⌘V.
    struct Probe: @unchecked Sendable {
        fileprivate let element: AXUIElement
        fileprivate let role: String?
        fileprivate let isEditableField: Bool
        /// False for Chromium and Electron apps; see the type comment.
        fileprivate let focusIsReliable: Bool
        fileprivate let reading: Reading

        var summary: String { "\(role ?? "no role")\(focusIsReliable ? "" : ", web")" }
    }

    fileprivate struct Reading: Equatable {
        var caret: Int?
        var characters: Int?

        var isReadable: Bool { caret != nil || characters != nil }
    }

    /// Chromium and WebKit expose contenteditable (Gmail's compose box,
    /// Slack's message box) as AXTextArea, so these cover web editors too.
    private static let editableRoles: Set<String> = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
        "AXSearchField",
    ]

    private static let callTimeout: Float = 0.1
    private static let pollInterval: UInt64 = 120_000_000
    /// How long a host gets to process the ⌘V. Electron apps are the slow
    /// ones; this matches the window the pasteboard was held for before the
    /// verifier existed, measured from the ⌘V as it was then.
    private static let settleWindow: TimeInterval = 1.5

    private static let queue = DispatchQueue(label: "com.dictify.paste-verify", qos: .userInitiated)

    /// Reads the focused element. Call right before posting the ⌘V. Returns
    /// nil when there is nothing to compare against afterwards.
    static func probe() async -> Probe? {
        await AXAccess.run(on: queue) {
            guard let pid = AXAccess.focusedApplicationPID() else { return nil }
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            // A terminal's "field" is the whole scrollback, which can hold
            // secrets that commands printed, and its length changes on its own
            // while a command runs. Never read it.
            guard !AXAccess.isTerminal(bundleID) else { return nil }

            let app = AXUIElementCreateApplication(pid)
            guard let element = AXAccess.element(app, kAXFocusedUIElementAttribute as CFString, timeout: callTimeout) else {
                return nil
            }
            let role = AXAccess.role(of: element)
            return Probe(
                element: element,
                role: role,
                isEditableField: editableRoles.contains(role ?? ""),
                focusIsReliable: AXAccess.exposesFocusReliably(pid: pid, bundleID: bundleID),
                reading: read(element)
            )
        }
    }

    /// Waits for the field to show the paste, and reports what it saw.
    ///
    /// Only `landed` returns early. Every other verdict comes back no sooner
    /// than `settleWindow` after the call, because the caller restores the
    /// user's clipboard as soon as it has one: a host that has not yet read
    /// the pasteboard would then paste the user's old clipboard instead of
    /// the dictation. Terminals are the everyday case - they are never
    /// probed, and Terminal.app reads the pasteboard well after a restore
    /// made the moment the ⌘V was posted.
    static func verify(_ probe: Probe?) async -> Verdict {
        let deadline = Date().addingTimeInterval(settleWindow)
        let verdict = await watch(probe, until: deadline)
        if verdict != .landed {
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
        }
        return verdict
    }

    private static func watch(_ probe: Probe?, until deadline: Date) async -> Verdict {
        guard let probe else { return .unknown }

        guard probe.reading.isReadable else {
            // Nothing to watch. A text field we cannot read could still have
            // taken the text; a file list, a table or a canvas in a native app
            // could not.
            if probe.isEditableField { return .unknown }
            return probe.focusIsReliable ? .missed : .unknown
        }

        while Date() < deadline {
            do {
                try await Task.sleep(nanoseconds: pollInterval)
            } catch {
                return .unknown
            }
            let now = await AXAccess.run(on: queue) { read(probe.element) }
            guard now.isReadable else {
                // The element went away: a field rebuilt after the paste, a
                // window closed. Nothing left to compare.
                return .unknown
            }
            if now != probe.reading {
                return .landed
            }
        }

        // Nothing moved. In a text field that means the paste did not take; in
        // anything else, only a native app's focus is trustworthy enough to
        // call it.
        //
        // A grid that pastes into a *selected* cell (Numbers, Excel) is the
        // false positive here: it reads like a native non-editable element
        // that never changes. It costs a spurious "⌘V to paste" and the
        // clipboard held for the park window, never a lost dictation. The
        // verdict is logged with the role so the rule can be narrowed if it
        // turns up in practice.
        if probe.isEditableField { return .missed }
        return probe.focusIsReliable ? .missed : .unknown
    }

    /// On `queue`.
    private static func read(_ element: AXUIElement) -> Reading {
        Reading(
            caret: AXAccess.selectedRange(element).map(\.location),
            characters: AXAccess.copy(element, kAXNumberOfCharactersAttribute as CFString) as? Int
        )
    }
}
