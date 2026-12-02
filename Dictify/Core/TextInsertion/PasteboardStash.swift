import Cocoa

/// Owns the system pasteboard while Dictify borrows it to paste a dictation,
/// and parks a dictation that never reached the field so the user can paste it
/// by hand with ⌘V.
///
/// Three rules hold for everything Dictify puts on the pasteboard:
///
/// - **It is concealed.** Every write carries the nspasteboard.org
///   "concealed" marker, so clipboard managers (Raycast, Alfred, Maccy, Paste)
///   skip recording the transcription in their history. Spec:
///   http://nspasteboard.org
/// - **It never outlives `Constants.Clipboard.parkDuration`.** The ceiling is
///   armed by `takeOver` itself, so a release that never runs - a throttled
///   app, a cancelled task - still cannot leave a dictation on the clipboard.
/// - **The user's own clipboard comes back.** Every item and type is
///   snapshotted, so images, files, RTF and URLs survive the round trip. It is
///   put back when the paste is done with, when the park expires, or when the
///   app quits - but only while Dictify's write is still the latest thing on
///   the pasteboard. Once another app has written, the pasteboard is theirs
///   and restoring would clobber it.
@MainActor
final class PasteboardStash {
    static let shared = PasteboardStash()

    /// Identifies one takeover. Only the holder can release or keep it: a
    /// newer dictation supersedes the token an older one still holds.
    struct Token: Equatable {
        fileprivate let id: Int
    }

    private var nextID = 1
    private var owner: Token?
    /// `pasteboard.changeCount` right after our own write. A different count
    /// means another app owns the pasteboard now.
    private var ownedChangeCount = 0
    /// What the user had before Dictify's first write of the current run.
    private var userSnapshot: Snapshot?
    private var expiry: Task<Void, Never>?

    private init() {}

    /// Writes `text` for a ⌘V and arms the hard expiry. The caller then either
    /// `release`s it (the paste landed) or `keep`s it (it did not).
    func takeOver(with text: String) -> Token {
        let pasteboard = NSPasteboard.general
        // When our own earlier write is still there, what sits on the
        // pasteboard now is a parked dictation, not the user's clipboard - the
        // snapshot we already hold is the one to put back.
        if !holdsPasteboard {
            userSnapshot = Snapshot(pasteboard)
        }
        pasteboard.clearContents()
        Self.writeConcealed(text, to: pasteboard)
        ownedChangeCount = pasteboard.changeCount

        let token = Token(id: nextID)
        nextID += 1
        owner = token
        arm(token)
        return token
    }

    /// Writes `text` for the user to paste by hand, without a ⌘V of our own.
    /// For the dictations Dictify knows it cannot insert (a secure field, a
    /// keystroke macOS refuses to post). Returns false when the text could
    /// not be left on the pasteboard.
    @discardableResult
    func park(_ text: String) -> Bool {
        keep(takeOver(with: text))
    }

    /// The paste is done with: put the user's clipboard back now.
    func release(_ token: Token) {
        guard owner == token else { return }
        expiry?.cancel()
        expiry = nil
        guard holdsPasteboard else {
            // Another app wrote after us. The pasteboard is theirs now.
            Log.ui.notice("Clipboard rewritten by another app - leaving it alone")
            forget()
            return
        }
        restoreUserClipboard()
    }

    /// The dictation did not reach the field: leave it on the pasteboard for
    /// the user to paste, until the expiry armed by `takeOver` puts their own
    /// clipboard back. Returns false when our text is no longer there.
    @discardableResult
    func keep(_ token: Token) -> Bool {
        guard owner == token, holdsPasteboard else { return false }
        Log.ui.notice("Dictation parked on the clipboard for \(Int(Constants.Clipboard.parkDuration), privacy: .public)s")
        return true
    }

    /// Puts the user's clipboard back now, synchronously. For app termination:
    /// a park still live then would otherwise outlive the process that
    /// promised to clear it.
    func restoreOnTerminate() {
        guard holdsPasteboard else { return }
        expiry?.cancel()
        expiry = nil
        restoreUserClipboard()
    }

    // MARK: - Ownership

    private var holdsPasteboard: Bool {
        owner != nil && NSPasteboard.general.changeCount == ownedChangeCount
    }

    /// Arms the hard ceiling on how long Dictify's text may sit on the
    /// pasteboard. Deadline-based, not duration-based: a Mac that slept
    /// through the window expires the park on the next tick rather than
    /// extending it by the time it was asleep.
    private func arm(_ token: Token) {
        expiry?.cancel()
        let deadline = Date().addingTimeInterval(Constants.Clipboard.parkDuration)
        expiry = Task { [weak self] in
            while true {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { break }
                do {
                    try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                } catch {
                    return
                }
            }
            guard let self, self.owner == token else { return }
            guard self.holdsPasteboard else {
                self.forget()
                return
            }
            Log.ui.notice("Parked dictation expired - clipboard restored")
            self.restoreUserClipboard()
        }
    }

    private func restoreUserClipboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        userSnapshot?.write(to: pasteboard)
        forget()
    }

    private func forget() {
        owner = nil
        userSnapshot = nil
        ownedChangeCount = 0
    }

    // MARK: - Writing

    /// Writes `text` alongside the nspasteboard.org "concealed" marker so
    /// third-party clipboard managers skip recording it.
    private static func writeConcealed(_ text: String, to pasteboard: NSPasteboard) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.writeObjects([item])
    }

    // MARK: - Snapshot

    /// Every item and type on the pasteboard, not just the string, so images,
    /// files, RTF and URLs survive the round trip.
    private struct Snapshot {
        private let items: [[String: Data]]

        init(_ pasteboard: NSPasteboard) {
            var items: [[String: Data]] = []
            for item in pasteboard.pasteboardItems ?? [] {
                var byType: [String: Data] = [:]
                for type in item.types {
                    if let data = item.data(forType: type) {
                        byType[type.rawValue] = data
                    }
                }
                if !byType.isEmpty {
                    items.append(byType)
                }
            }
            self.items = items
        }

        /// Call after `clearContents()`; an empty snapshot leaves the
        /// pasteboard empty, which is what the user had.
        func write(to pasteboard: NSPasteboard) {
            guard !items.isEmpty else { return }
            pasteboard.writeObjects(items.map { byType in
                let item = NSPasteboardItem()
                for (type, data) in byType {
                    item.setData(data, forType: NSPasteboard.PasteboardType(type))
                }
                return item
            })
        }
    }
}
