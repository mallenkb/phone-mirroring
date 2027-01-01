import Foundation

/// Reports the first touch or power press on the phone itself.
///
/// The phone filters hardware events before sending a fixed token to the Mac.
final class PhoneWakeInputMonitor: @unchecked Sendable {
    enum Input: String, Equatable, Sendable {
        case touch
        case powerButton
    }

    /// Filter before the adb shell boundary, including stderr on the PTY.
    /// Some phones put touch and power on the same input node.
    static func phoneCommand(includeTouch: Bool) -> String {
        let devices = includeTouch ? "*BTN_TOUCH*|*KEY_POWER*" : "*KEY_POWER*"
        let touch = includeTouch ? "EV_KEY:BTN_TOUCH:DOWN) echo touch;;" : ""
        return """
        exec 2>/dev/null
        getevent -pl | while read -r line; do
            case "$line" in
                "add device"*) node=${line##*: };;
                \(devices)) case "$node" in /dev/input/event[0-9]*) echo "$node";; esac;;
            esac
        done | sort -u | {
            while read -r node; do
                getevent -l "$node" </dev/null | while read -r type key state rest; do
                    case "$type:$key:$state" in
                        \(touch)
                        EV_KEY:KEY_POWER:DOWN) echo powerButton;;
                    esac
                done &
            done
            wait
        }
        """
    }

    let includeTouch: Bool
    private let serial: String?
    private let retryDelay: TimeInterval
    private let onInput: @Sendable (Input) -> Void
    /// Owns every mutable field below.
    private let queue = DispatchQueue(label: "PhoneRelay.phone-wake-input")
    private var process: Process?
    private var pending = ""
    private var isFinished = false
    private var quickExits = 0
    private var retryGeneration = 0

    init(serial: String?, includeTouch: Bool = true, retryDelay: TimeInterval = 2, onInput: @escaping @Sendable (Input) -> Void) {
        self.serial = serial
        self.includeTouch = includeTouch
        self.retryDelay = retryDelay
        self.onInput = onInput
    }

    func start() {
        queue.async { self.launch() }
    }

    func stop() {
        queue.async { self.finish() }
    }

    /// A regular Android status check recovered. Skip the remaining backoff.
    func connectionRestored() {
        queue.async {
            guard !self.isFinished, self.process == nil else { return }
            self.retryGeneration &+= 1
            self.quickExits = 0
            self.launch()
        }
    }

    private func finish() {
        isFinished = true
        if let process, process.isRunning { process.terminate() }
        process = nil
        pending = ""
    }

    private func launch() {
        guard !isFinished, process == nil else { return }
        guard let adb = Tooling.toolPath(named: "adb") else {
            didExit(ranFor: 0)
            return
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: adb)
        process.environment = Tooling.processEnvironment(for: "adb")
        process.arguments = ScrcpyServerHost.adbBaseArguments(serial: serial)
            + ["shell", "-tt", Self.phoneCommand(includeTouch: includeTouch)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let startedAt = Date()
        let generation = retryGeneration
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.queue.async {
                guard generation == self.retryGeneration else { return }
                self.receive(data)
            }
        }
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.didExit(ranFor: Date().timeIntervalSince(startedAt)) }
        }
        do {
            try process.run()
            self.process = process
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            didExit(ranFor: 0)
        }
    }

    private func receive(_ data: Data) {
        guard !isFinished else { return }
        pending += String(decoding: data, as: UTF8.self)
        // "\r\n" is a single Character, so match on isNewline.
        while let end = pending.firstIndex(where: \.isNewline) {
            let line = String(pending[..<end])
            pending.removeSubrange(...end)
            if let input = Input(rawValue: line), includeTouch || input == .powerButton {
                finish()
                onInput(input)
                return
            }
        }
    }

    private func didExit(ranFor duration: TimeInterval) {
        guard !isFinished else { return }
        process = nil
        pending = ""
        // Back off on unsupported phones without giving up after a brief outage.
        quickExits = duration < 10 ? min(quickExits + 1, 8) : 0
        let delay = min(60, retryDelay * Double(1 << max(0, quickExits - 2)))
        if quickExits == 3 { Logger.local("Phone wake monitor unavailable. Retrying while the display is off.") }
        retryGeneration &+= 1
        let generation = retryGeneration
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.retryGeneration == generation else { return }
            self.launch()
        }
    }
}
