import AppKit

/// Decides what a Mac key press types on the phone.
extension MirrorSession {
    /// The modifiers that make a key a shortcut. Caps Lock is left out: ⌘V is
    /// still ⌘V while it is on.
    nonisolated static func shortcutModifiers(of event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(.capsLock)
    }

    /// The characters a key press puts in the phone's focused field, or nil
    /// when it isn't text. Shift, Option, Caps Lock and the number keypad all
    /// change which character macOS reports, so that character is what's sent.
    /// Holding a key repeats it.
    nonisolated static func phoneText(for event: NSEvent) -> String? {
        guard event.type == .keyDown,
              event.modifierFlags.isDisjoint(with: [.command, .control]),
              let text = event.characters,
              !text.isEmpty,
              text.unicodeScalars.allSatisfy(isTypeable) else {
            return nil
        }
        return text
    }

    private nonisolated static func isTypeable(_ scalar: Unicode.Scalar) -> Bool {
        // AppKit reports F-keys, Clear and similar as private-use characters.
        let functionKeys: ClosedRange<UInt32> = 0xF700...0xF8FF
        return !functionKeys.contains(scalar.value)
            && scalar.properties.generalCategory != .control
    }
}
