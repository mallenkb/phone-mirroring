import Foundation

enum AndroidDeviceLockState: Equatable {
    case locked
    case unlocked
    case unknown
}

/// Reads Android's keyguard state over the mirror session's existing ADB
/// transport. ADB's `-s` selector accepts both physical USB serials and
/// wireless `host:port` serials, so the probe is transport-neutral.
struct AndroidDeviceLockStateProbe {
    /// Each probe is a `dumpsys window policy` on the phone. Two seconds
    /// still shows the locked overlay promptly at half the phone-side cost.
    nonisolated static let pollingIntervalNanoseconds: UInt64 = 2_000_000_000

    nonisolated static func adbArguments(serial: String?) -> [String] {
        var arguments: [String] = []
        if let serial, !serial.isEmpty {
            arguments += ["-s", serial]
        }
        arguments += ["shell", "dumpsys", "window", "policy"]
        return arguments
    }

    struct Reading: Equatable {
        var lock: AndroidDeviceLockState
        /// nil when the phone did not say.
        var isAsleep: Bool?
    }

    private nonisolated static func normalizedFields(_ output: String) -> [String] {
        output
            .split(whereSeparator: \Character.isNewline)
            .map { line in
                line
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: " ", with: "")
                    .lowercased()
            }
    }

    /// Android stays "awake" while only the display is off, so this is true
    /// only when the phone itself went to sleep.
    nonisolated static func parseIsAsleep(_ output: String) -> Bool? {
        let key = "interactivestate=interactive_state_"
        guard let field = normalizedFields(output).first(where: { $0.hasPrefix(key) }) else { return nil }
        switch field.dropFirst(key.count) {
        case "sleep", "going_to_sleep": return true
        case "awake", "waking": return false
        default: return nil
        }
    }

    nonisolated static func parse(_ output: String) -> AndroidDeviceLockState {
        let fields = normalizedFields(output)

        // Prefer KeyguardStateMonitor's value when available. Samsung and
        // AOSP builds both expose this field, while nearby fields such as
        // `showingAndNotOccluded` are not the lock state and must be ignored.
        for key in ["misshowing", "iskeyguardshowing", "mshowinglockscreen", "showing"] {
            let values = fields.compactMap { field -> Bool? in
                guard field.hasPrefix("\(key)=") else { return nil }
                let value = field.dropFirst(key.count + 1)
                if value.hasPrefix("true") { return true }
                if value.hasPrefix("false") { return false }
                return nil
            }
            if values.contains(true) { return .locked }
            if values.contains(false) { return .unlocked }
        }

        return .unknown
    }

    nonisolated static func currentReading(serial: String?) async -> Reading {
        let arguments = adbArguments(serial: serial)
        return await Task.detached(priority: .utility) {
            let output = Tooling.run("adb", arguments: arguments, timeout: 2)
            return Reading(lock: parse(output), isAsleep: parseIsAsleep(output))
        }.value
    }
}
