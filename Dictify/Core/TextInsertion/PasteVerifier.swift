import AppKit
import ApplicationServices
import Foundation

/// Checks whether the ⌘V Dictify posted actually put the dictation into the
/// focused field, so a dictation that went nowhere can be parked on the
/// clipboard instead of vanishing when the pasteboard is restored.
///
/// Two witnesses, read in this order:
///
/// - **The focused element.** Its caret and character count only - never its
///   text. Both are one cheap AX attribute each, so polling a large document
///   costs the same as polling a search box. If either moves, the paste
///   landed. If nothing moves, that means a miss only where the focus can be
///   trusted: a readable text field, or a native app. Chromium browsers and
///   Electron apps expose their page tree only to a client that asks for it,
///   so there a non-editable (or missing) focused element says nothing - a
///   ⌘V into Slack or Obsidian works perfectly while AX shows nothing at all.
///   With the page tree on, a focused page, panel or button with nothing
///   editable in it is trusted too: a ⌘V there went nowhere, except on a web
///   whiteboard (see `stillVerdict`).
/// - **The clipboard.** The dictation is written lazily, so an app that takes
///   the ⌘V asks Dictify for the text (`ClipboardReads`). This decides
///   wherever the focused element cannot: nothing read means nothing took
///   the paste, in any app. A read is weaker - Chrome reads on every ⌘V - so
///   it only counts where the focus cannot call a miss.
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
        /// Cannot be told from here: something read the clipboard before the
        /// ⌘V, and the focused element says nothing. Treated like `landed`,
        /// the same as before the clipboard was watched.
        case unknown
    }

    /// What the focused element looked like before the ⌘V.
    struct Probe: @unchecked Sendable {
        fileprivate let app: AXUIElement
        fileprivate let element: AXUIElement
        fileprivate let role: String?
        fileprivate let isEditableField: Bool
        /// False for Chromium and Electron apps; see the type comment.
        fileprivate let focusIsReliable: Bool
        /// Page content in a Chromium or Electron app with nothing editable
        /// in it. See `AXAccess.isNonEditablePageContent`.
        fileprivate let isPageWithoutField: Bool
        fileprivate let reading: Reading

        var summary: String {
            "\(role ?? "no role")\(focusIsReliable ? "" : ", web")\(isPageWithoutField ? ", nothing editable" : "")"
        }
    }

    fileprivate struct Reading: Equatable {
        var caret: Int?
        var characters: Int?

        var isReadable: Bool { caret != nil || characters != nil }
    }

    private static let callTimeout: Float = 0.1
    /// How long a host that read the dictation keeps the pasteboard before
    /// the user's clipboard is put back. A read is the start of a paste, not
    /// its end: Chrome reads several types in turn.
    private static let readGrace: TimeInterval = 0.5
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
            let isEditableField = AXAccess.isEditableRole(role)
            let focusIsReliable = AXAccess.exposesFocusReliably(pid: pid, bundleID: bundleID)
            return Probe(
                app: app,
                element: element,
                role: role,
                isEditableField: isEditableField,
                focusIsReliable: focusIsReliable,
                isPageWithoutField: !focusIsReliable && !isEditableField
                    && AXAccess.isNonEditablePageContent(element, role: role, timeout: callTimeout),
                reading: read(element)
            )
        }
    }

    /// What the clipboard said about the ⌘V.
    enum ClipboardSignal: Sendable {
        /// An app read the dictation this long after the ⌘V.
        case read(after: TimeInterval)
        /// Something read it before the ⌘V was posted - a clipboard manager
        /// that ignores the concealed marker. The target's own read, if any,
        /// cannot be seen any more.
        case readBeforePaste
        /// Nothing read it within the window.
        case notRead

        var summary: String {
            switch self {
            case .read(let after): return "Clipboard read \(Int(after * 1000)) ms after the ⌘V"
            case .readBeforePaste: return "Clipboard read before the ⌘V - the paste cannot be seen"
            case .notRead: return "Clipboard not read within \(Int(settleWindow * 1000)) ms of the ⌘V"
            }
        }
    }

    /// Waits for the paste to show, and reports what it saw.
    ///
    /// Two witnesses decide it. The clipboard: the dictation is written
    /// lazily, so an app that takes the ⌘V has to ask Dictify for the text
    /// (`ClipboardReads`). The field: its caret or length moves.
    ///
    /// - The field moved: landed.
    /// - Accessibility can call a miss (a readable text field that did not
    ///   move, a native app whose focus is not a text field, or a page with
    ///   nothing editable in it): it decides. Chrome reads the clipboard on
    ///   every ⌘V, even with only the page focused, so a read cannot overrule
    ///   it. Unless the ⌘V moved focus to a text field: then the clipboard
    ///   decides.
    /// - Otherwise the clipboard decides: read means landed, not read means
    ///   missed. A read before the ⌘V spoils it, and the verdict is `unknown`.
    ///
    /// Only `landed` returns early. Every other verdict comes back no sooner
    /// than `settleWindow` after the ⌘V, because the caller restores the
    /// user's clipboard as soon as it has one. A landed read is still given
    /// `readGrace` before the restore: a host that read the text may not be
    /// done with the pasteboard yet.
    static func verify(_ probe: Probe?, reads: ClipboardReads, postedAt: Date) async -> (Verdict, ClipboardSignal) {
        let deadline = postedAt.addingTimeInterval(settleWindow)
        let verdict = await watch(probe, reads: reads, postedAt: postedAt, until: deadline)
        if verdict != .landed {
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
        }
        return (verdict, signal(reads, postedAt: postedAt))
    }

    private static func watch(_ probe: Probe?, reads: ClipboardReads, postedAt: Date, until deadline: Date) async -> Verdict {
        // What accessibility says if nothing moves: `missed` only where its
        // view of the focus can be trusted, `unknown` everywhere else.
        var accessibility = stillVerdict(probe)
        // A page's caret and length move with the page (a feed loading, a
        // video's captions), not with a paste: only a field is watched there.
        var watchField = probe?.reading.isReadable == true && probe?.isPageWithoutField != true

        while Date() < deadline {
            do {
                try await Task.sleep(nanoseconds: pollInterval)
            } catch {
                return .unknown
            }
            if watchField, let probe {
                let now = await AXAccess.run(on: queue) { read(probe.element) }
                if !now.isReadable {
                    // The element went away: a field rebuilt after the paste,
                    // a window closed. Nothing left to compare; the clipboard
                    // decides from here.
                    watchField = false
                    accessibility = .unknown
                } else if now != probe.reading {
                    return .landed
                }
            }
            if accessibility == .unknown,
               case .read(let after) = signal(reads, postedAt: postedAt),
               Date() >= postedAt.addingTimeInterval(after + readGrace) {
                return .landed
            }
        }

        if accessibility == .missed, let probe, !probe.isEditableField,
           await AXAccess.run(on: queue, { focusMovedToField(from: probe) }) {
            // The ⌘V took focus to a text box - a page that sends any paste
            // to its composer. Whether the text went in is the clipboard's to
            // say.
            accessibility = .unknown
        }
        if accessibility == .missed { return .missed }
        switch signal(reads, postedAt: postedAt) {
        case .read: return .landed
        case .notRead: return .missed
        case .readBeforePaste: return .unknown
        }
    }

    /// The verdict accessibility gives when nothing in the focused element
    /// moves.
    ///
    /// Two known false positives, both accepted:
    ///
    /// - A grid that pastes into a *selected* cell (Numbers, Excel). It reads
    ///   like a native non-editable element that never changes.
    /// - A web whiteboard that turns a paste on the page into a text element
    ///   (Excalidraw, Figma, Miro, tldraw). It reads like a page with nothing
    ///   editable in it. The clipboard cannot overrule that here: Chrome reads
    ///   it on every ⌘V, so a whiteboard that took the text and a page that
    ///   ignored it (YouTube, ChatGPT with no composer focused) look the same.
    ///   Trusting the read would lose dictations on those pages again, as in
    ///   1.33. Reproduced on excalidraw.com, 2026-12-07.
    ///
    /// Either way the text goes in and is also parked: the user's clipboard
    /// is held for the park window, and a ⌘V in that time pastes the
    /// dictation a second time. Never a lost dictation. The verdict is logged
    /// with the role so the rule can be narrowed if it turns up in practice.
    private static func stillVerdict(_ probe: Probe?) -> Verdict {
        guard let probe else { return .unknown }
        if probe.isEditableField {
            // A text field we cannot read could still have taken the text.
            return probe.reading.isReadable ? .missed : .unknown
        }
        // A file list, a table or a canvas in a native app could not have
        // taken it, and nor could a page with nothing editable in it. Any
        // other focus in Chromium and Electron says nothing.
        return probe.focusIsReliable || probe.isPageWithoutField ? .missed : .unknown
    }

    /// On `queue`. True when focus is now on a different element, and it is
    /// a text field.
    private static func focusMovedToField(from probe: Probe) -> Bool {
        guard let now = AXAccess.element(probe.app, kAXFocusedUIElementAttribute as CFString, timeout: callTimeout),
              !CFEqual(now, probe.element) else {
            return false
        }
        return AXAccess.isEditableRole(AXAccess.role(of: now))
    }

    private static func signal(_ reads: ClipboardReads, postedAt: Date) -> ClipboardSignal {
        guard let first = reads.first else { return .notRead }
        let after = first.timeIntervalSince(postedAt)
        return after < 0 ? .readBeforePaste : .read(after: after)
    }

    /// On `queue`.
    private static func read(_ element: AXUIElement) -> Reading {
        Reading(
            caret: AXAccess.selectedRange(element).map(\.location),
            characters: AXAccess.copy(element, kAXNumberOfCharactersAttribute as CFString) as? Int
        )
    }
}
