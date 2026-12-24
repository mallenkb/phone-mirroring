import AppKit

/// Closing the phone window without quitting. The mirror stops and nothing
/// may bring it back except the user (INVARIANTS.md rule 25).
@MainActor
extension AppModel {
    struct ClosedPhoneWindow: Equatable {
        /// False when the user had already pressed Disconnect.
        var resumesMirror: Bool
        /// True when a pairing code was on screen.
        var resumesPairing: Bool
    }

    var isPhoneWindowClosed: Bool { closedPhoneWindow != nil }

    /// The red button on the mirror or connection window.
    func closePhoneWindow() {
        guard keepsRunningWhenClosed, !isFirstRunOnboardingActive else {
            NSApplication.shared.terminate(nil)
            return
        }
        closePhoneWindowToMenuBar()
    }

    func closePhoneWindowToMenuBar() {
        guard !isPhoneWindowClosed else { return }
        // Set first: stopping the mirror closes its toolbar, and AppKit then
        // asks whether the app should quit.
        closedPhoneWindow = ClosedPhoneWindow(
            resumesMirror: !isAutoReconnectSuppressedForManualDisconnect,
            resumesPairing: connectionCoordinator.qrPairingTask != nil
        )
        Logger.log("Phone window closed; staying in the menu bar")
        endForegroundLaunchPresentation()
        // The window may be closed halfway through connecting.
        cancelWirelessReconnectWork()
        stopMirroring(reason: "phone window closed")
        isPairing = false
        stopQRCodePairingSession()
        hideConnectionWindow()
    }

    /// The user asked for the phone again. Picks up where closing left off,
    /// so a phone they had disconnected stays disconnected.
    func reopenPhoneWindow() {
        guard let closed = closedPhoneWindow else { return }
        closedPhoneWindow = nil
        // Don't replay "Recording saved" from before the close.
        if captureCue?.isPersistent != true { captureCue = nil }
        if closed.resumesPairing { ensureQRCodePairingSession() }
        guard closed.resumesMirror else { return }
        resumeDiscoveryAfterManualConnect()
        setAutoConnectSuspendedForSelectedDevice(false)
        // The watcher starts a phone adb already lists; otherwise go find it.
        if !isSelectedDeviceOnline { attemptAutoReconnect() }
        wakeDeviceWatcher()
    }
}
