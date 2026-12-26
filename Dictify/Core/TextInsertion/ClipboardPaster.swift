import Cocoa

/// Apps known to break AX insertion. These skip straight to clipboard without
/// wasting a verification round-trip on AX.
private let clipboardOnlyBundleIDs: Set<String> = [
    "com.tinyspeck.slackmacgap",      // Slack
    "com.hnc.Discord",                 // Discord
    "notion.id",                       // Notion
    "com.electron.whatsapp",           // WhatsApp
    "WhatsApp"
]

enum ClipboardPasteOutcome: Sendable, Equatable {
    /// The ⌘V was posted. Whether the text landed is only known later, via
    /// the `onMiss` handler.
    case success
    case skippedSecureField
    case postEventDenied
}

@MainActor
final class ClipboardPaster {
    /// Posts a ⌘V for `text` and returns as soon as it is on its way, so the
    /// pipeline never waits on a slow host to finish pasting.
    ///
    /// The pasteboard is handed back to `PasteboardStash` afterwards: restored
    /// once the paste has landed, or kept for the user to paste by hand when
    /// it has not. `onMiss` is called in that second case - about 1.5 seconds
    /// after this returns.
    @discardableResult
    func paste(
        _ text: String,
        diagnostics: AccessibilityInserter.Diagnostics? = nil,
        onMiss: @escaping @MainActor () -> Void = {}
    ) -> ClipboardPasteOutcome {
        // Honour the secure-field signal from the AX pass. We must NOT paste
        // into password or protected fields; do nothing and bubble up.
        if diagnostics?.isSecureOrProtected == true {
            Log.ui.notice("Skipped clipboard paste into secure/protected field")
            return .skippedSecureField
        }

        // Checked before touching the pasteboard: without this we would
        // clobber the user's clipboard for a ⌘V that can never be posted.
        guard CGPreflightPostEventAccess() else {
            return .postEventDenied
        }

        let stash = PasteboardStash.shared
        let token = stash.takeOver(with: text)

        Task {
            // Let the pasteboard write settle before the keystroke, and read
            // the field in that time.
            async let settled: Void? = try? await Task.sleep(nanoseconds: 50_000_000)

            // Two witnesses: the field, read before the ⌘V and watched after
            // it, and the clipboard, which tells when an app asks for the
            // lazily written text. See `PasteVerifier`.
            let probe = await PasteVerifier.probe()
            _ = await settled
            let postedAt = Date()
            Self.simulatePaste()
            let (verdict, signal) = await PasteVerifier.verify(probe, reads: token.reads, postedAt: postedAt)
            Log.ui.notice("\(signal.summary, privacy: .public)")

            switch verdict {
            case .landed, .unknown:
                Log.ui.notice("Clipboard paste \(verdict.rawValue, privacy: .public) (\(probe?.summary ?? "no focus", privacy: .public))")
                stash.release(token)
            case .missed:
                Log.ui.error("Clipboard paste missed - nothing took the text (\(probe?.summary ?? "no focus", privacy: .public))")
                if stash.keep(token) {
                    onMiss()
                }
            }
        }

        return .success
    }

    nonisolated static func shouldSkipAccessibilityFor(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return clipboardOnlyBundleIDs.contains(bundleID)
    }

    private static func simulatePaste() {
        guard CGPreflightPostEventAccess() else {
            return
        }

        let source = CGEventSource(stateID: .hidSystemState)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false) else {
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cgAnnotatedSessionEventTap)
        keyUp.post(tap: .cgAnnotatedSessionEventTap)
    }
}
