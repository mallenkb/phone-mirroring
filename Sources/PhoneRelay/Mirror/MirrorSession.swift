import AppKit
import CoreMedia
import Foundation
import Network

/// Orchestrates a single in-process mirror session: spawns the scrcpy server,
/// reads the H.264 or H.265 stream, decodes via VideoToolbox, pushes samples into the
/// `MirrorRenderView`, and forwards input back over the control socket.
@MainActor
final class MirrorSession {
    enum SessionError: Error, CustomStringConvertible {
        case alreadyRunning
        case start(String)
        var description: String {
            switch self {
            case .alreadyRunning: return "Mirror is already running."
            case .start(let detail): return "Could not start mirror: \(detail)"
            }
        }
    }

    /// Stable enough range to avoid collisions across mirror sessions and any
    /// other adb usage. The actual port is picked by NWListener (port 0 is
    /// fine, but we want a deterministic forward, so pick one in this band).
    /// Random start so a second app instance doesn't race for the same ports.
    private static var nextPortOffset = UInt16.random(in: 0..<64)
    private static func allocatePort() -> UInt16 {
        let base: UInt16 = 37283
        let value = base + nextPortOffset
        nextPortOffset = (nextPortOffset + 1) % 64
        return value
    }

    private weak var model: AppModel?
    private weak var hostWindow: NSWindow?
    private let serial: String?
    private let geometryPhoneID: String?
    private var geometryTask: Task<Void, Never>?
    private let launchFrame: NSRect?
    private let scid: UInt32
    private let localPort: UInt16

    private var serverHost: ScrcpyServerHost?
    private var startupTask: Task<Void, Error>?
    private var stream: ScrcpyVideoStream?
    private var audioPlayer: MirrorAudioPlayer?
    private static var refreshCache: [String: (expires: TimeInterval, rates: [Int])] = [:]
    private static var tuning: [String: MirrorTuning] = [:]
    private var tuningKey: String?
    private var delivery: MirrorFrameDelivery?
    private var performanceTask: Task<Void, Never>?
    private var visibilityTask: Task<Void, Never>?
    private let launchTime = ProcessInfo.processInfo.systemUptime
    private var videoSuspended = false
    private var streamFPS = 60
    private var lastPresentation: TimeInterval = 0
    /// The format this session asked the phone for, fixed when it starts.
    var videoSelection = MirrorVideoSelection()
    var videoSupportStore = MirrorVideoSupportStore()
    /// Set when H.265 gave no usable picture; the model relaunches with H.264.
    private(set) var didFailOnVideoFormat = false
    private var firstPictureAt: Date?
    private(set) var controlChannel: ScrcpyControlChannel?
    /// Uses Android's clipboard protocol, preserving Unicode and line breaks.
    /// Callers must read back the focused phone editor before attempting Send.
    func pasteNotificationReply(_ text: String, serial expectedSerial: String) -> Bool {
        guard serial == expectedSerial, !isStopping, !didStop,
              let controlChannel, text.utf8.count < (1 << 18) - 14 else { return false }
        controlChannel.sendSetClipboard(text, paste: true)
        return true
    }
    private var clipboardBridge: ClipboardBridge?
    private var windowController: MirrorContentWindowController?
    private var screenOffTask: Task<Void, Never>?
    private var deviceLockMonitorTask: Task<Void, Never>?
    private var screenOffDeadline: Date?
    private var deviceLockState: AndroidDeviceLockState = .unknown
    private var screenPower = PhoneScreenPower()
    var isDeviceScreenDark: Bool { screenPower.isDark }
    private var wakeInputMonitor: PhoneWakeInputMonitor?
    private var wakeMonitorGeneration = 0
    /// Off in tests so they never reach a real phone.
    var watchesPhoneWakeInput = !Logger.isRunningUnderXCTest
    /// Someone woke the phone by hand, so the idle timer waits until the
    /// mirror is used again. Otherwise the display would go dark in their hand.
    private(set) var isIdleTimerWaitingForMirrorUse = false
    private var firstFrameDeadlineTask: Task<Void, Never>?

    private var streamWidth: UInt32 = 0
    private var streamHeight: UInt32 = 0
    private var streamDeviceName = ""
    private var isStopping = false
    private var didStop = false
    private var didNotifyReadyToDisplay = false

    /// A header proves the scrcpy socket opened, but some device/codec failures
    /// never deliver a decoded frame afterward. The audio stall watchdog cannot
    /// cover video-only sessions, so bound this initial visual readiness phase.
    nonisolated static let firstFrameTimeoutNanoseconds: UInt64 = 8_000_000_000
    /// Once an H.265 stream has announced itself its first picture is due at
    /// once, so give up sooner and fall back to H.264.
    nonisolated static let h265FirstFrameTimeoutNanoseconds: UInt64 = 4_000_000_000
    /// A display failure this soon after the first picture is the format's fault.
    nonisolated static let h265DecodeFailureWindow: TimeInterval = 10

    var onSessionEnded: ((NSRect?) -> Void)?
    var onReadyToDisplay: (() -> Void)?

    init(
        model: AppModel,
        serial: String?,
        launchFrame: NSRect? = nil,
        hostWindow: NSWindow? = nil
    ) {
        self.model = model
        self.hostWindow = hostWindow
        self.serial = serial
        // The usual selected-record lookup can fall back to a shared model name.
        // Reuse a shape only when this transport identifies one saved phone.
        geometryPhoneID = serial.flatMap { target in
            let matches = model.pairedPhones.filter { AppModel.recordMatchesSelectedADBSerial($0, selectedSerial: target) }
            return matches.count == 1 ? matches.first?.id : nil
        }
        self.launchFrame = launchFrame
        self.scid = UInt32.random(in: 1...UInt32(Int32.max))
        self.localPort = Self.allocatePort()
    }

    var usesHostWindow: Bool { hostWindow != nil }
    var hasPicture: Bool { windowController != nil }
    var window: NSWindow? { windowController?.window }

    func start() async throws {
        guard windowController == nil else { throw SessionError.alreadyRunning }

        let audioEnabled = (model?.shouldEnableMirrorAudioForNextSession() ?? false) && Self.supportsMirrorAudio(serial: serial)
        let preferredMaxFps = model?.mirrorMaxFps ?? 0
        let maxFps: Int
        if preferredMaxFps > 0 {
            maxFps = preferredMaxFps
            Logger.log("User-selected mirror max_fps=\(maxFps) serial=\(serial ?? "default")")
        } else {
            maxFps = await resolvedAutomaticMaxFps(serial: serial)
        }
        let wireless = AppModel.isWirelessTransport(serial: serial, network: model?.selectedDevice.network ?? "")
        let adapt = wireless && UserDefaults.standard.bool(forKey: MirrorTuning.key)
        let configuredSize = model?.mirrorMaxSize ?? 1600
        let configuredRate = model?.mirrorBitRateMbps ?? 8
        if adapt, let id = geometryPhoneID {
            tuningKey = "\(id):\(configuredSize):\(configuredRate):\(maxFps)"
        }
        let policy = tuningKey.flatMap { Self.tuning[$0] } ?? MirrorTuning()
        let videoSelection = await MirrorVideoSelection.resolve(
            format: model?.mirrorVideoFormat ?? .automatic,
            serial: serial,
            isWireless: wireless,
            store: videoSupportStore,
            preferProvenHEVC: adapt && policy.prefersHEVC
        )
        guard !Task.isCancelled, !didStop, !isStopping else { return }
        self.videoSelection = videoSelection
        let decoder = MirrorVideoDecoder(codec: videoSelection.codec)
        streamFPS = maxFps
        let delivery = MirrorFrameDelivery { [weak self] in self?.framesReady() }
        self.delivery = delivery
        Logger.log("MirrorSession audio enabled=\(audioEnabled) serial=\(serial ?? "default")")
        let stream = ScrcpyVideoStream(port: localPort, expectsAudio: audioEnabled)
        // The server parses bits per second as a signed Java int.
        let requestedMbps = max(1, configuredRate)
        let bitRateMbps = requestedMbps <= Int(Int32.max) / 1_000_000 ? requestedMbps : 8
        let thermal = ProcessInfo.processInfo.thermalState
        let limits = policy.limits(mbps: bitRateMbps, size: configuredSize,
                                   constrained: adapt && (thermal == .serious || thermal == .critical))
        let host = ScrcpyServerHost(options: ScrcpyServerHost.Options(
            scid: scid,
            localPort: localPort,
            videoBitRate: UInt32(limits.mbps) * 1_000_000,
            maxSize: UInt16(clamping: limits.size),
            maxFps: UInt16(clamping: maxFps),
            audio: audioEnabled,
            videoCodec: videoSelection.codec,
            serial: serial
        ))

        if audioEnabled, let audioPlayer = MirrorAudioPlayer() {
            self.audioPlayer = audioPlayer
            stream.onAudioPacket = { data in audioPlayer.enqueue(data) }
            audioPlayer.start()
        }

        stream.onHeader = delivery.header
        stream.onResize = delivery.resize
        stream.onPacket = { packet in
            if packet.isConfig || delivery.acceptsVideo {
                delivery.observePacket(pts: packet.pts)
                decoder.feed(packet)
            }
        }
        stream.onControl = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.didStop, !self.isStopping else {
                    connection.cancel()
                    return
                }
                self.attachControl(connection: connection)
            }
        }
        stream.onError = { [weak self] error in
            Logger.log("MirrorSession stream error: \(error)")
            Task { @MainActor in
                guard let self, !self.didStop, !self.isStopping else { return }
                if audioEnabled,
                   String(describing: error).localizedCaseInsensitiveContains("audio") {
                    self.model?.disableMirrorAudioAfterSessionFailure()
                }
                self.stopAfterServerFailure(reason: "stream error")
            }
        }
        decoder.onSample = delivery.submit

        do {
            try stream.start()
            self.stream = stream

            let onExit: (Int32, String) -> Void = { [weak self] code, output in
                Task { @MainActor in
                    Logger.log("scrcpy-server exited code=\(code) output=\(output.prefix(400))")
                    guard let self, !self.didStop, !self.isStopping else { return }
                    if audioEnabled,
                       ScrcpyServerHost.isRecoverableAudioStartupFailure(code: code, output: output) {
                        self.model?.disableMirrorAudioAfterSessionFailure()
                    }
                    self.stopAfterServerFailure(reason: "phone server exited code=\(code)")
                }
            }

            self.serverHost = host
            let startupTask = Self.startHostOffMain(host, onExit: onExit)
            self.startupTask = startupTask
            try await startupTask.value
            self.startupTask = nil
            guard !Task.isCancelled, !didStop, !isStopping else {
                Self.stopHostOffMain(host)
                return
            }
            // A running server may never deliver even the stream header.
            startFirstFrameDeadlineIfNeeded()
        } catch let error as ScrcpyServerHost.HostError {
            startupTask = nil
            serverHost = nil
            stream.stop()
            Self.stopHostOffMain(host)
            guard !Task.isCancelled, !didStop, !isStopping else { return }
            throw SessionError.start(error.description)
        } catch {
            startupTask = nil
            serverHost = nil
            stream.stop()
            Self.stopHostOffMain(host)
            guard !Task.isCancelled, !didStop, !isStopping else { return }
            throw SessionError.start(error.localizedDescription)
        }
    }

    /// Every stop logs why, so a mirror that ends is never a mystery in the
    /// log (2026-10-04: one ended with only "scrcpy-server exited code=15").
    func stop(reason: String) {
        guard !isStopping, !didStop else { return }
        isStopping = true
        didStop = true
        Logger.log("MirrorSession stopping reason=\(reason) serial=\(serial ?? "none")")

        performanceTask?.cancel()
        visibilityTask?.cancel()
        windowController?.renderView.cancelDisplayTick()
        delivery?.stop()
        if let stats = delivery?.summary {
            Logger.local("Mirror delivery " + stats.text)
            if let key = tuningKey, let fraction = stats.lateFraction, !didFailOnVideoFormat {
                if Self.tuning.count >= 32 && Self.tuning[key] == nil { Self.tuning.removeAll() }
                Self.tuning[key, default: MirrorTuning()].observe(codec: videoSelection.codec, lateFraction: fraction)
            }
        }
        delivery = nil
        startupTask?.cancel()
        startupTask = nil
        geometryTask?.cancel()
        geometryTask = nil
        let serverHost = serverHost
        let sessionEnded = onSessionEnded
        let finalWindowFrame = windowController?.window?.frame
        self.serverHost = nil
        onSessionEnded = nil
        onReadyToDisplay = nil

        clipboardBridge?.stop()
        clipboardBridge = nil
        screenOffTask?.cancel()
        screenOffTask = nil
        deviceLockMonitorTask?.cancel()
        deviceLockMonitorTask = nil
        wakeInputMonitor?.stop()
        wakeInputMonitor = nil
        firstFrameDeadlineTask?.cancel()
        firstFrameDeadlineTask = nil
        screenOffDeadline = nil
        moveTask?.cancel()
        pendingMove = nil
        controlChannel?.close()
        controlChannel = nil
        stream?.stop()
        stream = nil
        audioPlayer?.stop()
        audioPlayer = nil
        windowController?.dismissPresentation()
        windowController = nil
        sessionEnded?(finalWindowFrame)

        if let serverHost {
            Self.stopHostOffMain(serverHost)
        }
    }

    /// An H.265 session that dies before its first picture may simply be a
    /// phone that can't encode H.265. The socket closes a moment before the
    /// server's error text arrives, so wait briefly, then read the reason.
    private func stopAfterServerFailure(reason: String) {
        guard videoSelection.codec == .h265, windowController == nil, let serverHost else {
            stop(reason: reason)
            return
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, !self.didStop, !self.isStopping else { return }
            if ScrcpyServerHost.isVideoEncoderFailure(output: serverHost.capturedOutput) {
                self.stopForVideoFormatFailure(reason: reason)
            } else {
                self.stop(reason: reason)
            }
        }
    }

    private func stopForVideoFormatFailure(reason: String) {
        guard !didStop, !isStopping else { return }
        if let phoneID = videoSelection.phoneID {
            videoSupportStore[phoneID].h265Failed = true
            didFailOnVideoFormat = true
        }
        stop(reason: "H.265 failed: \(reason)")
    }

    private nonisolated static func startHostOffMain(
        _ host: ScrcpyServerHost,
        onExit: @escaping (Int32, String) -> Void
    ) -> Task<Void, Error> {
        runStartupOffMain {
            try host.prepareTunnel()
            try Task.checkCancellation()
            try host.start(onExit: onExit)
        }
    }

    nonisolated static func runStartupOffMain(_ operation: @escaping () throws -> Void) -> Task<Void, Error> {
        Task.detached(priority: .userInitiated) {
            try operation()
        }
    }

    nonisolated static func androidDisplayRefreshRates(in output: String) -> [Int] {
        var rates = Set<Int>()
        let scalarPattern = #"(?:fps|peakRefreshRate|mRefreshRate|refreshRate)\s*[=:]\s*([0-9]+(?:\.[0-9]+)?)"#
        for value in regexCapturedDoubles(pattern: scalarPattern, in: output) {
            if let rounded = Int(exactly: value.rounded()), rounded > 0 {
                rates.insert(rounded)
            }
        }

        let alternativesPattern = #"alternativeRefreshRates\s*=\s*\[([^\]]+)\]"#
        for list in regexCapturedStrings(pattern: alternativesPattern, in: output) {
            for value in regexCapturedDoubles(pattern: #"([0-9]+(?:\.[0-9]+)?)"#, in: list) {
                if let rounded = Int(exactly: value.rounded()), rounded > 0 {
                    rates.insert(rounded)
                }
            }
        }

        return rates.sorted()
    }

    nonisolated static func automaticMirrorMaxFps(
        androidRefreshRates: [Int],
        macRefreshRate: Int?
    ) -> Int {
        guard let phoneMax = androidRefreshRates.max(), phoneMax > 0 else {
            return macRefreshRate.map { max(1, $0) } ?? 60
        }
        guard let macRefreshRate, macRefreshRate > 0 else {
            return phoneMax
        }
        return max(1, min(phoneMax, macRefreshRate))
    }

    private func resolvedAutomaticMaxFps(serial: String?) async -> Int {
        let now = ProcessInfo.processInfo.systemUptime
        let androidRates: [Int]
        if let id = geometryPhoneID, let cached = Self.refreshCache[id], cached.expires > now {
            androidRates = cached.rates
        } else {
            androidRates = await Self.androidRefreshRates(serial: serial)
            if let id = geometryPhoneID, !androidRates.isEmpty {
                Self.refreshCache = Self.refreshCache.filter { $0.value.expires > now }
                Self.refreshCache[id] = (now + 600, androidRates)
            }
        }
        let screen = hostWindow?.screen ?? launchFrame.flatMap { frame in
            NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
        } ?? NSScreen.main
        let macRefresh = Self.currentMacRefreshRate(screen)
        let maxFps = Self.automaticMirrorMaxFps(
            androidRefreshRates: androidRates,
            macRefreshRate: macRefresh
        )
        Logger.log("Automatic mirror max_fps=\(maxFps) phoneRates=\(androidRates) macRefresh=\(macRefresh.map(String.init) ?? "unknown") serial=\(serial ?? "default")")
        return maxFps
    }

    private nonisolated static func androidRefreshRates(serial: String?) async -> [Int] {
        await Task.detached(priority: .userInitiated) {
            var args: [String] = []
            if let serial, !serial.isEmpty {
                args += ["-s", serial]
            }
            args += ["shell", "dumpsys", "display"]
            let output = Tooling.run("adb", arguments: args, timeout: 4)
            return androidDisplayRefreshRates(in: output)
        }.value
    }

    private static func currentMacRefreshRate(_ screen: NSScreen?) -> Int? {
        if let screenMax = screen?.maximumFramesPerSecond, screenMax > 0 {
            return screenMax
        }
        guard let screenNumber = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let displayID = CGDirectDisplayID(screenNumber.uint32Value)
        guard let mode = CGDisplayCopyDisplayMode(displayID), mode.refreshRate > 0 else {
            return nil
        }
        return Int(mode.refreshRate.rounded())
    }

    private nonisolated static func regexCapturedDoubles(pattern: String, in text: String) -> [Double] {
        regexCapturedStrings(pattern: pattern, in: text).compactMap(Double.init)
    }

    private nonisolated static func regexCapturedStrings(pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: text)
            else { return nil }
            return String(text[captureRange])
        }
    }

    private nonisolated static func stopHostOffMain(_ host: ScrcpyServerHost) {
        Task.detached(priority: .utility) {
            host.stop()
        }
    }

    // MARK: - Forwarding API (called from chrome / render view)

    func scaleWindow(by scale: CGFloat) {
        windowController?.scaleWindow(by: scale)
    }

    func centerWindow() {
        windowController?.centerWindow()
    }

    var acceptsKeyboardInput: Bool {
        windowController?.acceptsKeyboardInput == true
    }

    func turnDeviceScreenOff(reason: String = "user request") {
        setDeviceScreenPower(.off, reason: reason)
    }

    /// ⌘L controls the phone's display and never locks the phone.
    func toggleDeviceScreenPower() {
        if screenPower.isDark {
            turnDeviceScreenOn(reason: "keyboard shortcut")
        } else {
            turnDeviceScreenOff(reason: "keyboard shortcut")
        }
    }

    func turnDeviceScreenOn(reason: String) {
        guard setDeviceScreenPower(.normal, reason: reason) else { return }
        // Order matters: while the server holds the display off, it turns it
        // off again 200 ms after any wake key it is sent.
        controlChannel?.sendKeyEvent(.wakeUp)
        // The idle timer stops once it has fired, so start it again.
        scheduleAutomaticScreenOffIfNeeded()
    }

    /// Logged so a session that ends right after a display-power change can be
    /// tied to it or ruled out (display-power OFF once aborted the scrcpy
    /// server on the S906B; INVARIANTS.md rule 18).
    @discardableResult
    private func setDeviceScreenPower(_ mode: ScrcpyControlChannel.DisplayPowerMode, reason: String) -> Bool {
        guard let controlChannel else { return false }
        Logger.log("MirrorSession sending display power=\(mode == .off ? "off" : "on") reason=\(reason)")
        let previous = screenPower
        controlChannel.sendDisplayPowerMode(mode) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isStopping, !self.didStop else { return }
                self.screenPower.restoreAfterFailedWrite(previous)
                self.updateWakeInputMonitor()
                Logger.local("Phone display command could not be sent")
            }
        }
        switch mode {
        case .off: screenPower.didTurnDisplayOff()
        case .normal: screenPower.didTurnDisplayOn()
        }
        updateWakeInputMonitor()
        return true
    }

    /// A settings change takes effect even while the phone is dark. Ignore
    /// events already queued by a previous monitor or a previous dark period.
    func updateWakeInputMonitor() {
        let includeTouch = model?.tapPhoneToWake ?? true
        let needed = watchesPhoneWakeInput && screenPower.isDisplayOff && !didStop && !isStopping
        if let monitor = wakeInputMonitor {
            if needed && monitor.includeTouch == includeTouch { return }
            wakeMonitorGeneration &+= 1
            monitor.stop()
            wakeInputMonitor = nil
        }
        guard needed else { return }
        let generation = wakeMonitorGeneration
        let monitor = PhoneWakeInputMonitor(serial: serial, includeTouch: includeTouch) { [weak self] input in
            Task { @MainActor in
                guard let self, self.wakeMonitorGeneration == generation else { return }
                self.phoneWasUsed(input)
            }
        }
        wakeInputMonitor = monitor
        monitor.start()
    }

    func phoneWasUsed(_ input: PhoneWakeInputMonitor.Input) {
        guard screenPower.isDisplayOff, !didStop, !isStopping else { return }
        guard input != .touch || model?.tapPhoneToWake != false else { return }
        // Release scrcpy's display override. Only an explicit Mac command
        // may synthesize WAKEUP. Android owns power presses and locking.
        let reason = input == .touch ? "phone touched" : "phone power button"
        guard setDeviceScreenPower(.normal, reason: reason) else { return }
        screenOffTask?.cancel()
        screenOffTask = nil
        screenOffDeadline = nil
        isIdleTimerWaitingForMirrorUse = true
    }

    private var swipePoint: CGPoint?
    private var ignoreSwipeMomentum = false
    private var dragging = false
    private var pendingMove: CGPoint?
    private var moveTask: Task<Void, Never>?
    private var lastMove: UInt64 = 0

    // Coalesce only sub-4ms moves. Always flush the last position before up.
    private func sendMove(_ point: CGPoint) {
        pendingMove = point
        let elapsed = DispatchTime.now().uptimeNanoseconds - lastMove
        if elapsed >= 4_000_000 { flushMove(); return }
        guard moveTask == nil else { return }
        moveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000 - elapsed)
            guard !Task.isCancelled else { return }
            self?.flushMove()
        }
    }

    private func flushMove() {
        moveTask?.cancel()
        moveTask = nil
        guard let point = pendingMove else { return }
        pendingMove = nil
        lastMove = DispatchTime.now().uptimeNanoseconds
        controlChannel?.sendTouch(action: .move, normalized: point, button: ScrcpyControlChannel.buttonPrimary)
    }

    func endTrackpadSwipe() {
        guard let point = swipePoint else { return }
        flushMove()
        controlChannel?.sendTouch(action: .up, normalized: point)
        swipePoint = nil
    }

    func forwardPointerEvent(_ event: MirrorRenderView.PointerEvent,
                             in view: MirrorRenderView) {
        guard deviceLockState != .locked else { return }
        guard let controlChannel else { return }
        switch event.kind {
        case .down:
            endTrackpadSwipe()
            dragging = true
            recordMirrorActivity()
            model?.noteScreenRecordingTouch(at: event.normalized)
            showRecordingTouch(in: view, at: event.normalized)
            controlChannel.sendTouch(action: .down, normalized: event.normalized,
                                     button: ScrcpyControlChannel.buttonPrimary)
        case .dragged:
            recordMirrorActivity()
            model?.noteScreenRecordingTouch(at: event.normalized, isMove: true)
            showRecordingTouch(in: view, at: event.normalized, intensity: 0.7)
            sendMove(event.normalized)
        case .up:
            dragging = false
            flushMove()
            recordMirrorActivity()
            controlChannel.sendTouch(action: .up, normalized: event.normalized)
        case .moved:
            break // not a touch event on Android; ignore
        case .scroll:
            guard !dragging else { return }
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
                endTrackpadSwipe()
                ignoreSwipeMomentum = false
            }
            if !event.phase.intersection([.ended, .cancelled]).isEmpty {
                endTrackpadSwipe()
                return
            }
            if !event.momentum.isEmpty && ignoreSwipeMomentum { return }
            guard event.scrollDX != 0 || event.scrollDY != 0 else { return }
            recordMirrorActivity()
            model?.noteScreenRecordingScroll(at: event.normalized)
            showRecordingTouch(in: view, at: event.normalized, intensity: 0.92)
            let scrollSpeedPercent = model?.mirrorScrollSpeedPercent ?? 35
            let scrollFeel = model?.mirrorScrollFeel ?? .balanced
            let deltaX = AppModel.shapedMirrorScrollDelta(
                event.scrollDX,
                speedPercent: scrollSpeedPercent,
                feel: scrollFeel
            )
            let deltaY = AppModel.shapedMirrorScrollDelta(
                event.scrollDY,
                speedPercent: scrollSpeedPercent,
                feel: scrollFeel
            )
            if !event.phase.isEmpty && (swipePoint != nil ||
                    (abs(deltaX) >= 0.5 && abs(deltaX) > abs(deltaY) * 1.4)) {
                if swipePoint == nil {
                    ignoreSwipeMomentum = true
                    controlChannel.sendTouch(action: .down, normalized: event.normalized,
                                             button: ScrcpyControlChannel.buttonPrimary)
                }
                var point = swipePoint ?? event.normalized
                point.x = min(1, max(0, point.x - deltaX / 420))
                swipePoint = point
                sendMove(point)
            } else if event.phase.isEmpty && event.momentum.isEmpty &&
                Self.shouldUseHorizontalTrackpadSwipe(deltaX: deltaX, deltaY: deltaY) {
                controlChannel.sendHorizontalTrackpadSwipe(normalized: event.normalized, deltaX: deltaX)
            } else {
                controlChannel.sendScroll(normalized: event.normalized, deltaX: deltaX, deltaY: deltaY)
            }
        }
    }

    private func showRecordingTouch(in view: MirrorRenderView, at normalized: CGPoint, intensity: CGFloat = 1) {
        guard model?.isRecording == true else { return }
        view.showTouchIndicator(
            at: normalized,
            intensity: intensity,
            size: model?.screenRecordingTouchSize ?? .max
        )
    }

    nonisolated static func shouldUseHorizontalTrackpadSwipe(deltaX: CGFloat, deltaY: CGFloat) -> Bool {
        let absX = abs(deltaX)
        let absY = abs(deltaY)
        return absX >= 6 && absX >= absY * 1.4
    }

    func forwardKeyEvent(_ event: NSEvent) {
        // Before the lock check: a phone that went to sleep is usually locked,
        // and this is how its screen comes back.
        if Self.isMirrorCommandShortcut(event) {
            guard !event.isARepeat, controlChannel != nil, NSApp.isActive else { return }
            recordMirrorActivity()
            toggleDeviceScreenPower()
            return
        }
        guard deviceLockState != .locked else { return }

        guard let controlChannel, acceptsKeyboardInput, NSApp.isActive else { return }
        if event.type == .keyDown || event.type == .keyUp || event.type == .systemDefined {
            recordMirrorActivity()
        }

        if event.type == .keyDown,
           Self.shortcutModifiers(of: event) == .command,
           Self.isEnterKey(event) {
            controlChannel.sendControlKeyEvent(.enter)
            return
        }

        // ⌘V: push the current Mac clipboard and ask scrcpy to paste it into
        // the focused field. Do not also inject Android Ctrl+V here; fields
        // that honor both mechanisms would insert the same clipboard twice.
        if event.type == .keyDown,
           Self.shortcutModifiers(of: event) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            guard model?.clipboardSyncEnabled ?? true else { return }
            clipboardBridge?.pasteToDevice()
            return
        }

        if let shortcutKey = Self.androidCommandShortcutKey(for: event) {
            controlChannel.sendControlKeyEvent(shortcutKey)
            return
        }

        if let mapped = Self.androidKey(for: event) {
            guard let action = Self.androidKeyAction(for: event) else { return }
            controlChannel.sendKeyEvent(mapped, action: action)
            return
        }

        guard let text = Self.phoneText(for: event) else { return }
        controlChannel.sendText(text)
    }

    /// Right-click on the phone's screen: Android's Back.
    func goBack() {
        guard deviceLockState != .locked, let controlChannel else { return }
        recordMirrorActivity()
        controlChannel.sendKeyEvent(.back)
    }

    /// Text dropped on the phone goes into the field that has focus there.
    func pasteDroppedText(_ text: String) {
        guard deviceLockState != .locked, let controlChannel else { return }
        recordMirrorActivity()
        if let clipboardBridge {
            clipboardBridge.paste(text)
        } else {
            controlChannel.sendSetClipboard(text, paste: true)
        }
    }

    // MARK: - Stream lifecycle

    func handleHeader(_ header: ScrcpyVideoStream.StreamHeader) {
        guard Self.isValidStreamSize(width: header.width, height: header.height) else {
            Logger.log("MirrorSession rejected invalid header size: \(header.width)x\(header.height)")
            stop(reason: "invalid stream header")
            return
        }
        streamWidth = header.width
        streamHeight = header.height
        streamDeviceName = header.deviceName
        Logger.log("MirrorSession header: device=\(header.deviceName) codec=\(String(format: "0x%08x", header.codecID)) size=\(header.width)x\(header.height)")
        controlChannel?.updateDeviceSize(width: header.width, height: header.height)
        // Keep the full decoding allowance once the header arrives.
        firstFrameDeadlineTask?.cancel()
        firstFrameDeadlineTask = nil
        startFirstFrameDeadlineIfNeeded()
    }

    func showPerformance(_ enabled: Bool) {
        performanceTask?.cancel()
        windowController?.renderView.setPerformanceText(nil)
        guard enabled, let delivery, !videoSuspended else { return }
        var start = ProcessInfo.processInfo.systemUptime
        var previous = delivery.counters
        performanceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, let view = self.windowController?.renderView else { return }
                let current = delivery.counters
                let now = ProcessInfo.processInfo.systemUptime
                let fps = Double(current.frames - previous.frames) / max(0.001, now - start)
                let count = current.deliveries - previous.deliveries
                let wait = (current.queueTime - previous.queueTime) * 1000 / Double(max(1, count))
                let delay = count > 0 ? String(format: "%.1f ms", wait) : "idle"
                view.setPerformanceText("  \(self.videoSelection.codec.title)  ·  \(Int(fps.rounded())) fps  ·  Queue \(delay)  ·  \(current.skipped) skipped  ")
                start = now
                previous = current
            }
        }
    }

    func updateVisibility(_ visible: Bool) {
        visibilityTask?.cancel()
        if visible {
            let wasSuspended = videoSuspended
            videoSuspended = false
            if wasSuspended { showPerformance(UserDefaults.standard.bool(forKey: MirrorTuning.showStatsKey)) }
            delivery?.setSuspended(false)
            return
        }
        // Ignore transient occlusion during presentation and fullscreen changes.
        visibilityTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let self, !self.didStop,
                  self.controlChannel != nil, self.windowController != nil,
                  self.model?.isRecording != true else { return }
            self.windowController?.renderView.cancelDisplayTick()
            self.showPerformance(false)
            self.videoSuspended = true
            self.delivery?.setSuspended(true)
        }
    }

    private func framesReady() {
        guard !didStop, !isStopping else { return }
        // Keep first frames and normal arrivals immediate. Only wait for a
        // screen tick when oversupplying the current screen or decoder.
        if #available(macOS 14.0, *), let view = windowController?.renderView,
           !videoSuspended, let screen = view.window?.screen {
            let hz = max(1, screen.maximumFramesPerSecond)
            let elapsed = ProcessInfo.processInfo.systemUptime - lastPresentation
            let overproducing = streamFPS > hz && elapsed < 0.85 / Double(hz)
            if overproducing || !view.sampleBufferDisplayLayer.isReadyForMoreMediaData {
                view.onNextDisplayTick { [weak self] in self?.drainFrames() }
                return
            }
        }
        drainFrames()
    }

    private func drainFrames() {
        guard let batch = delivery?.take() else { return }
        if !batch.frames.isEmpty { lastPresentation = ProcessInfo.processInfo.systemUptime }
        deliver(batch)
    }

    private func deliver(_ batch: MirrorFrameDelivery.Batch) {
        guard !didStop, !isStopping else { return }
        if let header = batch.header { handleHeader(header) }
        if let (w, h) = batch.size { handleResize(width: w, height: h) }
        guard !didStop, !isStopping, !videoSuspended else { return }
        if batch.needsReset { controlChannel?.resetVideo() }
        for (index, frame) in batch.frames.enumerated() {
            guard !didStop, !isStopping else { return }
            // Decode stale references but present just the newest picture of a burst.
            if index + 1 < batch.frames.count, windowController != nil,
               let attachments = CMSampleBufferGetSampleAttachmentsArray(frame.sample, createIfNecessary: true) {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            handleDecodedSample(frame.sample, isKeyFrame: frame.key)
        }
    }

    private func handleDecodedSample(_ sample: CMSampleBuffer, isKeyFrame: Bool) {
        if let windowController {
            if videoSelection.codec == .h265,
               windowController.renderView.hasDisplayFailure,
               let firstPictureAt,
               Date().timeIntervalSince(firstPictureAt) < Self.h265DecodeFailureWindow {
                stopForVideoFormatFailure(reason: "picture could not be shown")
                return
            }
            windowController.renderView.enqueue(sample, isKeyFrame: isKeyFrame)
            return
        }

        guard streamWidth > 0, streamHeight > 0, let model else { return }
        firstPictureAt = Date()
        Logger.local("Mirror first sample ms=\(Int((ProcessInfo.processInfo.systemUptime - launchTime) * 1000))")
        firstFrameDeadlineTask?.cancel()
        firstFrameDeadlineTask = nil
        let deviceName = streamDeviceName
        let usesHostedPresentation = hostWindow != nil
        let controller = MirrorContentWindowController(
            model: model,
            session: self,
            launchFrame: launchFrame,
            hostWindow: hostWindow,
            prepareRenderView: { renderView in
                renderView.setLoadingDeviceName(deviceName)
                if usesHostedPresentation {
                    renderView.enqueueFirstVisibleFrame(sample, isKeyFrame: isKeyFrame)
                } else {
                    renderView.enqueue(sample, isKeyFrame: isKeyFrame)
                }
            }
        )
        windowController = controller
        showPerformance(UserDefaults.standard.bool(forKey: MirrorTuning.showStatsKey))
        scheduleAutomaticScreenOffIfNeeded()
        startDeviceLockMonitoringIfNeeded()
        controller.show()
        controller.setStreamSize(width: streamWidth, height: streamHeight)
        refreshDisplayGeometry()
        controlChannel?.updateDeviceSize(width: streamWidth, height: streamHeight)
        notifyReadyToDisplay()
    }

    func startFirstFrameDeadlineIfNeeded() {
        guard windowController == nil, firstFrameDeadlineTask == nil else { return }
        // Before the header, silence is as likely to be the connection.
        let isWaitingOnH265Picture = videoSelection.codec == .h265 && streamWidth > 0
        let timeout = isWaitingOnH265Picture
            ? Self.h265FirstFrameTimeoutNanoseconds
            : Self.firstFrameTimeoutNanoseconds
        firstFrameDeadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeout)
            guard !Task.isCancelled,
                  let self,
                  !self.didStop,
                  !self.isStopping,
                  self.windowController == nil else { return }
            self.firstFrameDeadlineTask = nil
            Logger.log("MirrorSession first-frame timeout; ending stalled launch")
            if isWaitingOnH265Picture {
                self.stopForVideoFormatFailure(reason: "first-frame timeout")
            } else {
                self.stop(reason: "first-frame timeout")
            }
        }
    }

    private func notifyReadyToDisplay() {
        guard !didNotifyReadyToDisplay else { return }
        didNotifyReadyToDisplay = true
        onReadyToDisplay?()
    }

    private func handleResize(width: UInt32, height: UInt32) {
        guard Self.isValidStreamSize(width: width, height: height) else {
            Logger.log("MirrorSession rejected invalid resize: \(width)x\(height)")
            stop(reason: "invalid resize")
            return
        }
        endTrackpadSwipe()
        streamWidth = width
        streamHeight = height
        Logger.log("MirrorSession resize: \(width)x\(height)")
        windowController?.setStreamSize(width: width, height: height)
        refreshDisplayGeometry()
        controlChannel?.updateDeviceSize(width: width, height: height)
    }

    /// Run after the first picture and on Android stream changes, never on a
    /// Mac window resize. A newer stream cancels delivery.
    func refreshDisplayGeometry() {
        geometryTask?.cancel()
        geometryTask = nil
        guard !didStop, !isStopping, let windowController, let model else { return }
        // Classic corners ignore the shape, but the crop still needs the size.
        guard let serial, !serial.isEmpty else {
            windowController.setDisplayGeometry(nil)
            return
        }
        let stream = CGSize(width: Int(streamWidth), height: Int(streamHeight))
        let cached = geometryPhoneID.flatMap { model.mirrorGeometryByPhone[$0] }
        // A 180-degree turn can swap corners without changing the stream size.
        let reuse = cached?.canReuse(for: stream) == true
        windowController.setDisplayGeometry(reuse ? cached : nil)
        guard !Logger.isRunningUnderXCTest else { return }
        geometryTask = Task.detached(priority: .utility) { [weak self] in
            // Coalesce rapid encoder restarts while rotating or folding.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            guard let geometry = AndroidDisplayGeometry.read(serial: serial),
                  geometry.matches(stream: stream) else {
                if !Task.isCancelled {
                    Logger.local(reuse
                        ? "Mirror kept cached corners because display geometry was unavailable."
                        : "Mirror used default rounding because no compatible display geometry was available.")
                }
                return
            }
            await self?.applyDisplayGeometry(geometry)
        }
    }

    private func applyDisplayGeometry(_ geometry: MirrorDisplayGeometry) {
        guard !Task.isCancelled, !didStop, !isStopping, let model else { return }
        if let geometryPhoneID { model.mirrorGeometryByPhone[geometryPhoneID] = geometry }
        Logger.local(geometry.outline == nil
            ? "Mirror matched the Android corner radii."
            : "Mirror matched the Android display outline.")
        windowController?.setDisplayGeometry(geometry)
    }

    private func attachControl(connection: NWConnection) {
        guard !didStop, !isStopping else {
            connection.cancel()
            return
        }
        let channel = ScrcpyControlChannel(connection: connection, startConnection: false) { [weak self] text in
            Task { @MainActor in self?.clipboardBridge?.deviceClipboardChanged(text) }
        }
        attachControl(channel: channel)
    }

    func attachControl(channel: ScrcpyControlChannel) {
        if streamWidth > 0, streamHeight > 0 {
            channel.updateDeviceSize(width: streamWidth, height: streamHeight)
        }
        controlChannel = channel

        setClipboardSyncEnabled(model?.clipboardSyncEnabled ?? true)
    }

    func setClipboardSyncEnabled(_ enabled: Bool) {
        guard let controlChannel else {
            clipboardBridge?.stop()
            clipboardBridge = nil
            return
        }

        if enabled {
            guard clipboardBridge == nil else { return }
            let bridge = ClipboardBridge(channel: controlChannel)
            bridge.onPrivateItemSkipped = { [weak self] in
                self?.model?.showPasswordNotSharedNotice()
            }
            bridge.start()
            clipboardBridge = bridge
        } else {
            clipboardBridge?.stop()
            clipboardBridge = nil
        }
    }

    func scheduleAutomaticScreenOffIfNeeded() {
        screenOffTask?.cancel()
        screenOffTask = nil
        screenOffDeadline = nil
        isIdleTimerWaitingForMirrorUse = false
        guard windowController != nil, !didStop, !isStopping,
              model?.mirrorScreenOffAfterThirtySecondsEnabled == true else { return }
        recordMirrorActivity()
        screenOffTask = Self.idlePowerTask(
            deadline: { [weak self] in
                guard let self, !self.didStop, !self.isStopping,
                      self.model?.mirrorScreenOffAfterThirtySecondsEnabled == true else { return nil }
                return self.screenOffDeadline
            },
            isActive: { NSApp.isActive },
            turnOff: { [weak self] in self?.applyIdlePowerSaving() }
        )
    }

    static func idlePowerTask(
        deadline: @escaping () -> Date?,
        isActive: @escaping () -> Bool,
        turnOff: @escaping () -> Void
    ) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled, let nextDeadline = deadline() {
                // An expired deadline while the app is inactive must still yield
                // the main actor so activation and cancellation can run.
                let delay = min(Self.automaticScreenOffDelay, max(0.5, nextDeadline.timeIntervalSinceNow))
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let currentDeadline = deadline() else { return }
                guard isActive(),
                      Self.shouldTurnScreenOff(now: Date(), deadline: currentDeadline) else { continue }
                turnOff()
                return
            }
        }
    }

    private func startDeviceLockMonitoringIfNeeded() {
        guard deviceLockMonitorTask == nil else { return }
        let serial = serial
        deviceLockMonitorTask = Task { [weak self] in
            var missingReading = false
            while !Task.isCancelled {
                guard let commandCount = self?.screenPower.commandCount else { return }
                let reading = await AndroidDeviceLockStateProbe.currentReading(serial: serial)
                guard !Task.isCancelled, let self, !self.didStop, !self.isStopping else { return }
                let unavailable = reading.lock == .unknown && reading.isAsleep == nil
                if missingReading && !unavailable { self.wakeInputMonitor?.connectionRestored() }
                missingReading = unavailable
                self.screenPower.observe(isAsleep: reading.isAsleep, asOf: commandCount)
                self.updateWakeInputMonitor()
                self.applyDeviceLockState(reading.lock)
                try? await Task.sleep(nanoseconds: AndroidDeviceLockStateProbe.pollingIntervalNanoseconds)
            }
        }
    }

    private func applyDeviceLockState(_ state: AndroidDeviceLockState) {
        guard state != .unknown, state != deviceLockState else { return }
        if state == .locked {
            endTrackpadSwipe()
            dragging = false
            pendingMove = nil
        }
        deviceLockState = state
        Logger.log("Android device lock state changed: \(state == .locked ? "locked" : "unlocked")")
        windowController?.renderView.setDeviceLocked(state == .locked)
    }

    private func recordMirrorActivity(now: Date = Date()) {
        guard model?.mirrorScreenOffAfterThirtySecondsEnabled ?? true else { return }
        if isIdleTimerWaitingForMirrorUse {
            scheduleAutomaticScreenOffIfNeeded()
            return
        }
        screenOffDeadline = Self.screenOffDeadline(after: now, delay: Self.automaticScreenOffDelay)
    }

    /// Turns the phone display off after the idle timeout while keeping the
    /// mirror stream running.
    private func applyIdlePowerSaving() {
        turnDeviceScreenOff(reason: "idle \(Int(Self.automaticScreenOffDelay))s")
        screenOffDeadline = nil
    }

    nonisolated static let automaticScreenOffDelay: TimeInterval = 30

    nonisolated static func screenOffDeadline(after activityDate: Date, delay: TimeInterval) -> Date {
        activityDate.addingTimeInterval(delay)
    }

    nonisolated static func shouldTurnScreenOff(now: Date, deadline: Date) -> Bool {
        now >= deadline
    }

    private static func isValidStreamSize(width: UInt32, height: UInt32) -> Bool {
        width > 0
            && height > 0
            && width <= ScrcpyVideoStream.maxStreamDimension
            && height <= ScrcpyVideoStream.maxStreamDimension
            && UInt64(width) * UInt64(height) <= ScrcpyVideoStream.maxStreamPixels
    }

    nonisolated static func supportsMirrorAudio(serial: String?) -> Bool {
        true
    }

    static func androidKey(for event: NSEvent) -> ScrcpyControlChannel.AndroidKey? {
        if event.type == .systemDefined, event.subtype.rawValue == 8 {
            // NX_KEYTYPE_* media-key codes carried in the upper half of data1.
            switch (event.data1 >> 16) & 0xFFFF {
            case 0: return .volumeUp
            case 1: return .volumeDown
            case 7: return .volumeMute
            case 16: return .mediaPlayPause
            case 17: return .mediaNext
            case 18: return .mediaPrevious
            default: return nil
            }
        }
        guard event.type == .keyDown || event.type == .keyUp else {
            return nil
        }

        // macOS virtual key codes (kVK_*).
        switch event.keyCode {
        case 0x35: return .back     // Escape
        case 0x30: return .tab
        case 0x24, 0x4C: return .enter
        case 0x33: return .delete
        case 0x75: return .forwardDelete
        case 0x6F: return .volumeUp      // F12 / volume up
        case 0x67: return .volumeDown    // F11 / volume down
        case 0x6D: return .volumeMute    // F10 / mute
        case 0x7E: return .dpadUp
        case 0x7D: return .dpadDown
        case 0x7B: return .dpadLeft
        case 0x7C: return .dpadRight
        case 0x74: return .pageUp        // Page Up (fn+Up)
        case 0x79: return .pageDown      // Page Down (fn+Down)
        case 0x73: return .moveHome      // Home (fn+Left) — jump to start of line
        case 0x77: return .moveEnd       // End (fn+Right) — jump to end of line
        default: return nil
        }
    }

    static func isEnterKey(_ event: NSEvent) -> Bool {
        event.keyCode == 0x24 || event.keyCode == 0x4C
    }

    static func isVolumeKeyEvent(_ event: NSEvent) -> Bool {
        switch androidKey(for: event) {
        case .volumeUp, .volumeDown, .volumeMute:
            return true
        default:
            return false
        }
    }

    static func isMirrorCommandShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              Self.shortcutModifiers(of: event) == .command,
              let key = event.charactersIgnoringModifiers?.lowercased() else {
            return false
        }
        return key == "l"
    }

    static func androidCommandShortcutKey(for event: NSEvent) -> ScrcpyControlChannel.AndroidKey? {
        guard event.type == .keyDown,
              Self.shortcutModifiers(of: event) == .command,
              let key = event.charactersIgnoringModifiers?.lowercased() else {
            return nil
        }

        switch key {
        case "a": return .a
        case "c": return .c
        case "x": return .x
        case "z": return .z
        default: return nil
        }
    }

    static func isSelectAllShortcut(_ event: NSEvent) -> Bool {
        androidCommandShortcutKey(for: event) == .a
    }

    static func androidKeyAction(for event: NSEvent) -> ScrcpyControlChannel.KeyAction? {
        if event.type == .systemDefined, event.subtype.rawValue == 8 {
            switch (event.data1 >> 8) & 0xFF {
            case 0xA: return .down
            case 0xB: return .up
            default: return nil
            }
        }

        switch event.type {
        case .keyDown: return .down
        case .keyUp: return .up
        default: return nil
        }
    }
}
