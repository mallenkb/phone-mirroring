import AppKit
import Foundation

/// Keeps the macOS pasteboard and the Android device clipboard in sync while a
/// mirror session is active.
///
/// - Phone → Mac: the scrcpy server pushes a clipboard message whenever the
///   device clipboard changes (its `clipboard_autosync` is on by default); the
///   control channel delivers it to `deviceClipboardChanged(_:)`.
/// - Mac → phone: macOS has no clipboard-change notification, so we poll
///   `NSPasteboard.changeCount` and forward new text with SET_CLIPBOARD.
///
/// `lastText` guards both directions against echo loops: text we just received
/// is never sent back, and text we just sent is never re-applied locally.
///
/// Anything a password manager marks as private is never shared automatically.
/// ⌘V still types it into the phone, because that is the user asking for it.
@MainActor
final class ClipboardBridge {
    private weak var channel: ScrcpyControlChannel?
    private let pasteboard: NSPasteboard
    private var pollTask: Task<Void, Never>?
    private var lastChangeCount: Int
    private var lastText: String?

    /// Called when a newly copied private item was kept on the Mac.
    var onPrivateItemSkipped: (() -> Void)?

    /// Markers password managers put beside a secret: the shared convention
    /// from nspasteboard.org, and 1Password's older one.
    static let privateTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("com.agilebits.onepassword")
    ]

    private static let pollInterval: UInt64 = 500_000_000 // 0.5s in ns
    /// scrcpy reads at most this much text from one typing message.
    private static let maxTypedBytes = 300

    init(channel: ScrcpyControlChannel, pasteboard: NSPasteboard = .general) {
        self.channel = channel
        self.pasteboard = pasteboard
        self.lastChangeCount = pasteboard.changeCount
    }

    func start() {
        // Seed the device with whatever is currently on the Mac clipboard so the
        // user can paste it on the phone right away. The server suppresses the
        // echo for text it is actively applying, so this does not loop back.
        if case .shareable(let text) = readHostClipboard() {
            lastText = text
            channel?.sendSetClipboard(text)
        }

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pollInterval)
                self?.pollHostClipboard()
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// ⌘V in the mirror window: push the current Mac clipboard and ask the
    /// device to paste it into the focused field. Records the text so the poller
    /// does not redundantly resend it.
    func pasteToDevice() {
        switch readHostClipboard() {
        case .empty:
            return
        case .shareable(let text):
            lastChangeCount = pasteboard.changeCount
            paste(text)
        case .restricted(let text):
            lastChangeCount = pasteboard.changeCount
            // Typing keeps the secret off the phone's clipboard. The phone can
            // only be relied on to type plain ASCII, and a password with a
            // missing character is worse than one that was pasted.
            if text.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }),
               text.utf8.count <= Self.maxTypedBytes {
                channel?.sendText(text)
            } else {
                paste(text)
            }
        }
    }

    /// Puts `text` into the phone's focused field by way of its clipboard.
    func paste(_ text: String) {
        lastText = text
        channel?.sendSetClipboard(text, paste: true)
    }

    /// Phone → Mac. Called (hopped to the main actor) by the control channel.
    func deviceClipboardChanged(_ text: String) {
        guard !text.isEmpty, text != lastText else { return }
        lastText = text
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        // Record the bump we just caused so the poller treats it as in-sync.
        lastChangeCount = pasteboard.changeCount
    }

    private enum HostClipboard {
        case empty
        case shareable(String)
        case restricted(String)
    }

    private func readHostClipboard() -> HostClipboard {
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return .empty }
        // Look for the marker after reading the text. If a password lands in
        // between, this sees its marker and nothing is shared.
        let isPrivate = !Self.privateTypes.isDisjoint(with: pasteboard.types ?? [])
        return isPrivate ? .restricted(text) : .shareable(text)
    }

    /// Mac → phone.
    func pollHostClipboard() {
        let changeCount = pasteboard.changeCount
        guard changeCount != lastChangeCount else { return }
        lastChangeCount = changeCount

        switch readHostClipboard() {
        case .empty:
            return
        case .restricted:
            onPrivateItemSkipped?()
        case .shareable(let text):
            guard text != lastText else { return }
            lastText = text
            channel?.sendSetClipboard(text)
        }
    }
}
