import Foundation

/// What Phone Relay knows about the phone's own display.
///
/// Turning the display off leaves Android awake: the phone stays unlocked,
/// touches work and the mirror keeps running. That is different from the phone
/// being asleep, which Phone Relay only learns by asking Android.
struct PhoneScreenPower: Equatable {
    /// Phone Relay turned the display off and nothing has turned it on since.
    private(set) var isDisplayOff = false
    private(set) var isAsleep = false
    /// Goes up with every command, so an answer Android gave before the latest
    /// command can be recognised and ignored.
    private(set) var commandCount = 0

    var isDark: Bool { isDisplayOff || isAsleep }

    mutating func didTurnDisplayOff() {
        isDisplayOff = true
        commandCount += 1
    }

    mutating func didTurnDisplayOn() {
        isDisplayOff = false
        isAsleep = false
        commandCount += 1
    }

    /// Roll back only the failed command. Advance the generation so a late
    /// status read cannot replace the restored state.
    mutating func restoreAfterFailedWrite(_ previous: PhoneScreenPower) {
        guard commandCount == previous.commandCount + 1 else { return }
        isDisplayOff = previous.isDisplayOff
        isAsleep = previous.isAsleep
        commandCount += 1
    }

    /// `asOf` is `commandCount` from before Android was asked.
    mutating func observe(isAsleep: Bool?, asOf: Int) {
        guard let isAsleep, asOf == commandCount else { return }
        self.isAsleep = isAsleep
        // Waking a sleeping phone turns its display on, so our "off" is over.
        if isAsleep { isDisplayOff = false }
    }
}
