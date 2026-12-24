import AppKit
import Carbon.HIToolbox

/// ⌥⌘P from any app. macOS delivers registered hot keys without the
/// Accessibility permission a keyboard monitor would need.
@MainActor
final class GlobalShortcut {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    /// Nil when macOS refuses the shortcut, for example because another app
    /// already registered it.
    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)
        )
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue()
                DispatchQueue.main.async { shortcut.action() }
                return noErr
            },
            1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard installed == noErr else { return nil }
        let identifier = EventHotKeyID(signature: OSType(0x5052_4C59), id: 1) // "PRLY"
        let registered = RegisterEventHotKey(
            UInt32(keyCode), UInt32(modifiers), identifier,
            GetApplicationEventTarget(), 0, &hotKey
        )
        guard registered == noErr else {
            Logger.log("Global shortcut unavailable: status \(registered)")
            if let handler { RemoveEventHandler(handler) }
            return nil
        }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }

    static func showOrHidePhone(action: @escaping () -> Void) -> GlobalShortcut? {
        GlobalShortcut(keyCode: kVK_ANSI_P, modifiers: optionKey | cmdKey, action: action)
    }
}
