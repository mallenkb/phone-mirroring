import AppKit
import XCTest
@testable import PhoneRelay

final class MirrorWindowChromeTests: XCTestCase {
    /// The chrome-reveal tests need the controller's window actually onscreen —
    /// `setChromeVisible` no-ops for a hidden/offscreen window. That requires a
    /// live window-server session; headless runs (CI over SSH, a sandbox with no
    /// display) can't bring a window onscreen, so `show()` leaves `isVisible`
    /// false. Skip there rather than report a false failure, checking the actual
    /// window the test depends on.
    @MainActor
    private func requireVisibleWindow(_ window: NSWindow?) throws {
        try XCTSkipUnless(
            window?.isVisible == true,
            "Requires an active window-server session; skipped in headless test runs."
        )
    }

    func testMirrorStartupDoesNotBlockMainActorDuringADBPreparation() async throws {
        let startupStarted = LockedFlag()
        let startupFinished = LockedFlag()
        let ping = LockedFlag()

        let startupTask = MirrorSession.runStartupOffMain {
            startupStarted.set()
            Thread.sleep(forTimeInterval: 2)
            startupFinished.set()
        }
        defer {
            startupTask.cancel()
        }

        let didStart = await waitForFlag(startupStarted)
        XCTAssertTrue(didStart)

        Task { @MainActor in
            ping.set()
        }

        let didPing = await waitForFlag(ping, timeout: 1)
        XCTAssertTrue(didPing, "Mirror startup must not block main-actor UI work while adb prepares the scrcpy tunnel.")
        XCTAssertFalse(startupFinished.value)
    }

    @MainActor
    func testNativeMirrorBorderlessWindowCanReceiveKeyboardFocus() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)

        XCTAssertTrue(window.canBecomeKey)
        XCTAssertTrue(window.canBecomeMain)
        XCTAssertTrue(controller.renderView.acceptsFirstResponder)
    }

    @MainActor
    func testNativeMirrorTitleUsesConnectedDeviceName() throws {
        let model = AppModel(startBackgroundServices: false)
        model.selectedDevice = MirrorDevice(
            id: "adb-RFCT10ZLTAJ",
            name: "SM-S906B",
            model: "SM-S906B",
            battery: 39,
            isCharging: false,
            network: "USB debugging",
            lastSeen: .now,
            states: [.mirroringReady, .companionConnected],
            adbSerial: "RFCT10ZLTAJ"
        )
        let session = MirrorSession(model: model, serial: model.selectedDevice.adbSerial)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)

        XCTAssertEqual(window.title, "SM-S906B")
        XCTAssertTrue(controller.chromeBarForTesting.allTextFieldValues.contains("SM-S906B"))
        XCTAssertFalse(controller.chromeBarForTesting.allTextFieldValues.contains("Android Device"))
    }

    @MainActor
    func testNativeMirrorTitleUpdatesWhenConnectedDeviceNameArrives() throws {
        let model = AppModel(startBackgroundServices: false)
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)

        model.selectedDevice = MirrorDevice(
            id: "adb-192.168.68.50:5555",
            name: "Work Phone",
            model: "SM-S906B",
            battery: 39,
            isCharging: false,
            network: "Wi-Fi debugging",
            lastSeen: .now,
            states: [.mirroringReady, .companionConnected],
            adbSerial: "192.168.68.50:5555"
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(window.title, "Work Phone")
        XCTAssertTrue(controller.chromeBarForTesting.allTextFieldValues.contains("Work Phone"))
    }

    func testOnboardingQuitDotUsesTrafficLightRedAndThinXStroke() {
        XCTAssertEqual(OnboardingWindowDotStyle.closeRedComponents.red, 1.0, accuracy: 0.001)
        XCTAssertEqual(OnboardingWindowDotStyle.closeRedComponents.green, 0.37, accuracy: 0.001)
        XCTAssertEqual(OnboardingWindowDotStyle.closeRedComponents.blue, 0.34, accuracy: 0.001)
        XCTAssertEqual(OnboardingWindowDotStyle.xStrokeWidth, 1.3, accuracy: 0.001)
    }

    func testScrcpyTextMessageEncodesUtf8Payload() {
        let message = ScrcpyControlChannel.textMessage(for: "Hi")

        XCTAssertEqual(Array(message), [1, 0, 0, 0, 2, 72, 105])
    }

    func testScrcpyKeycodeMessageEncodesControlAForSelectAll() {
        let message = ScrcpyControlChannel.keycodeMessage(
            action: .down,
            key: .a,
            metastate: ScrcpyControlChannel.metaCtrlOn
        )

        XCTAssertEqual(Array(message), [0, 0, 0, 0, 0, 29, 0, 0, 0, 0, 0, 0, 16, 0])
    }

    func testScrcpyKeycodeMessageEncodesControlXForCut() {
        let message = ScrcpyControlChannel.keycodeMessage(
            action: .down,
            key: .x,
            metastate: ScrcpyControlChannel.metaCtrlOn
        )

        XCTAssertEqual(Array(message), [0, 0, 0, 0, 0, 52, 0, 0, 0, 0, 0, 0, 16, 0])
    }

    func testScrcpyKeycodeMessageEncodesControlVForPaste() {
        let message = ScrcpyControlChannel.keycodeMessage(
            action: .down,
            key: .v,
            metastate: ScrcpyControlChannel.metaCtrlOn
        )

        XCTAssertEqual(Array(message), [0, 0, 0, 0, 0, 50, 0, 0, 0, 0, 0, 0, 16, 0])
    }

    func testScrcpyKeycodeMessageEncodesPhysicalControlModifier() {
        let down = ScrcpyControlChannel.keycodeMessage(
            action: .down,
            key: .ctrlLeft,
            metastate: ScrcpyControlChannel.metaCtrlOn
        )
        let up = ScrcpyControlChannel.keycodeMessage(
            action: .up,
            key: .ctrlLeft,
            metastate: 0
        )

        XCTAssertEqual(Array(down), [0, 0, 0, 0, 0, 113, 0, 0, 0, 0, 0, 0, 16, 0])
        XCTAssertEqual(Array(up), [0, 1, 0, 0, 0, 113, 0, 0, 0, 0, 0, 0, 0, 0])
    }

    @MainActor
    func testFunctionVolumeKeysMapToAndroidVolumeControls() throws {
        let mute = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 0x6D
        ))
        let down = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 0x67
        ))
        let up = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 0x6F
        ))

        XCTAssertEqual(MirrorSession.androidKey(for: mute), .volumeMute)
        XCTAssertEqual(MirrorSession.androidKey(for: down), .volumeDown)
        XCTAssertEqual(MirrorSession.androidKey(for: up), .volumeUp)
    }

    @MainActor
    func testHardwareVolumeKeysMapToAndroidVolumeControls() throws {
        let up = try XCTUnwrap(Self.mediaKeyEvent(keyType: 0))
        let down = try XCTUnwrap(Self.mediaKeyEvent(keyType: 1))
        let mute = try XCTUnwrap(Self.mediaKeyEvent(keyType: 7))

        XCTAssertEqual(MirrorSession.androidKey(for: up), .volumeUp)
        XCTAssertEqual(MirrorSession.androidKey(for: down), .volumeDown)
        XCTAssertEqual(MirrorSession.androidKey(for: mute), .volumeMute)
        XCTAssertEqual(MirrorSession.androidKeyAction(for: up), ScrcpyControlChannel.KeyAction.down)
    }

    @MainActor
    func testVolumeKeysDoNotForwardWhenMirrorIsNotKeyboardTarget() throws {
        let up = try XCTUnwrap(Self.mediaKeyEvent(keyType: 0))
        let functionUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 0x6F
        ))

        XCTAssertFalse(AppModel.shouldForwardKeyEventToMirrorSession(
            up,
            keyboardInputEnabled: true,
            hasMirrorSession: true,
            appIsActive: true,
            mirrorAcceptsKeyboardInput: false
        ))
        XCTAssertFalse(AppModel.shouldForwardKeyEventToMirrorSession(
            functionUp,
            keyboardInputEnabled: true,
            hasMirrorSession: true,
            appIsActive: false,
            mirrorAcceptsKeyboardInput: true
        ))
        XCTAssertTrue(AppModel.shouldForwardKeyEventToMirrorSession(
            up,
            keyboardInputEnabled: true,
            hasMirrorSession: true,
            appIsActive: true,
            mirrorAcceptsKeyboardInput: true
        ))
        XCTAssertFalse(AppModel.shouldConsumeForwardedKeyEvent(up))
    }

    @MainActor
    func testForwardedNonVolumeMirrorKeysAreConsumed() throws {
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 0x35
        ))

        XCTAssertTrue(AppModel.shouldConsumeForwardedKeyEvent(escape))
    }

    @MainActor
    func testCommandLForwardsToMirrorEvenWithoutKeyboardFocus() throws {
        let commandL = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "l",
            charactersIgnoringModifiers: "l",
            isARepeat: false,
            keyCode: 37
        ))

        XCTAssertTrue(AppModel.shouldForwardKeyEventToMirrorSession(
            commandL,
            keyboardInputEnabled: false,
            hasMirrorSession: true,
            appIsActive: true,
            mirrorAcceptsKeyboardInput: false
        ))
        XCTAssertTrue(AppModel.shouldConsumeForwardedKeyEvent(commandL))
    }

    @MainActor
    func testNonMediaSystemEventsAreIgnoredByAndroidKeyMapping() throws {
        let event = try XCTUnwrap(NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 7,
            data1: 1,
            data2: 1
        ))

        XCTAssertNil(MirrorSession.androidKey(for: event))
        XCTAssertNil(MirrorSession.androidKeyAction(for: event))
    }

    func testMirrorRenderViewFitsPortraitStreamInsideWideBounds() {
        let rect = MirrorRenderView.fittedVideoRect(
            for: CGSize(width: 1080, height: 2400),
            in: CGRect(x: 0, y: 0, width: 600, height: 800)
        )

        XCTAssertEqual(rect.height, 800)
        XCTAssertEqual(rect.width, 360)
        XCTAssertEqual(rect.minX, 120)
        XCTAssertEqual(rect.minY, 0)
    }

    func testMirrorRenderViewFitsPortraitStreamInsideShortBounds() {
        let rect = MirrorRenderView.fittedVideoRect(
            for: CGSize(width: 1080, height: 2400),
            in: CGRect(x: 0, y: 0, width: 360, height: 500)
        )

        XCTAssertEqual(rect.width, 225)
        XCTAssertEqual(rect.height, 500)
        XCTAssertEqual(rect.minX, 67.5)
        XCTAssertEqual(rect.minY, 0)
    }

    @MainActor
    func testWindowedVideoFillsAllEdgesAndFullscreenFitsTheWholePhone() {
        let view = MirrorRenderView(frame: CGRect(x: 0, y: 0, width: 400, height: 803))
        view.setStreamSize(width: 1080, height: 2160)
        XCTAssertEqual(view.sampleBufferDisplayLayer.videoGravity, .resize)
        XCTAssertEqual(view.sampleBufferDisplayLayer.frame, view.bounds)
        view.fitsFullscreen = true
        XCTAssertEqual(view.sampleBufferDisplayLayer.videoGravity, .resizeAspect)
        view.setStreamSize(width: 2160, height: 1080)
        view.frame = CGRect(x: 0, y: 0, width: 803, height: 400)
        view.fitsFullscreen = false
        XCTAssertEqual(view.sampleBufferDisplayLayer.videoGravity, .resize)
        XCTAssertEqual(view.sampleBufferDisplayLayer.frame, view.bounds)
    }

    @MainActor
    func testMirrorLoadingProgressAnimatesStatusAndDeviceNameAsOneUnit() {
        let renderView = MirrorRenderView(frame: NSRect(x: 0, y: 0, width: 390, height: 850))
        renderView.setLoadingDeviceName("Pixel 8 Pro")

        let progressViews = renderView.allSubviews.filter {
            NSStringFromClass(type(of: $0)).contains("LoadingProgressTextView")
        }

        XCTAssertEqual(progressViews.count, 1)
        XCTAssertEqual(progressViews.first?.allTextFieldValues, [
            "Connecting to",
            "Pixel 8 Pro",
            "Connecting to",
            "Pixel 8 Pro"
        ])
    }

    @MainActor
    func testMirrorLoadingCanRenderStatusWithoutDeviceName() {
        let renderView = MirrorRenderView(frame: NSRect(x: 0, y: 0, width: 390, height: 850))
        renderView.setLoadingText(statusText: "Switching to Wi-Fi", deviceName: "")

        let progressView = renderView.allSubviews.first {
            NSStringFromClass(type(of: $0)).contains("LoadingProgressTextView")
        }

        XCTAssertEqual(progressView?.allTextFieldValues, [
            "Switching to Wi-Fi",
            "",
            "Switching to Wi-Fi",
            ""
        ])
    }

    @MainActor
    func testMirrorLoadingBackgroundUsesBrandDarkCyan() throws {
        let loadingView = MirrorLoadingView(frame: NSRect(x: 0, y: 0, width: 390, height: 850))
        let gradientLayer = try XCTUnwrap(
            loadingView.layer?.sublayers?.compactMap { $0 as? CAGradientLayer }.first
        )
        let colors = try XCTUnwrap(gradientLayer.colors as? [CGColor])
        let expected = try XCTUnwrap(
            PhoneRelayBrand.deepCyanNSColor.usingColorSpace(.sRGB)
        )

        XCTAssertEqual(colors.count, 3)
        for color in colors {
            let actual = try XCTUnwrap(NSColor(cgColor: color)?.usingColorSpace(.sRGB))
            XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.001)
            XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.001)
            XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.001)
            XCTAssertEqual(actual.alphaComponent, expected.alphaComponent, accuracy: 0.001)
        }
    }

    @MainActor
    func testNewMirrorWindowSupersedesOlderMirrorWindows() throws {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        let firstSession = MirrorSession(model: model, serial: nil)
        let secondSession = MirrorSession(model: model, serial: nil)
        let first = MirrorContentWindowController(model: model, session: firstSession)
        let second = MirrorContentWindowController(model: model, session: secondSession)
        defer {
            first.window?.delegate = nil
            second.window?.delegate = nil
            first.close()
            second.close()
        }

        let firstWindow = try XCTUnwrap(first.window)
        let secondWindow = try XCTUnwrap(second.window)

        XCTAssertEqual(
            MirrorContentWindowController.supersededMirrorWindows(
                in: [firstWindow, secondWindow],
                activeWindow: secondWindow
            ),
            [firstWindow]
        )
    }

    func testConnectionOnboardingDoesNotUseDecorativeAnimatedGlowVisuals() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = packageRoot
            .appendingPathComponent("Sources/PhoneRelay/Views/FigmaMirrorExperienceView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        XCTAssertFalse(source.contains("AnimatedOnboardingBackdrop"))
        XCTAssertFalse(source.contains("ConnectionOrbVisual"))
        XCTAssertFalse(source.contains("MacOnboardingHeroVisual"))
        XCTAssertFalse(source.contains("MirroringLoopVisual"))
        XCTAssertFalse(source.contains("TimelineView(.animation)"))
        XCTAssertFalse(source.contains("RadialGradient"))
    }

    func testConnectionSetupKeepsOnboardingSurfaceMountedWhileConnecting() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = packageRoot
            .appendingPathComponent("Sources/PhoneRelay/Views/FigmaMirrorExperienceView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        XCTAssertTrue(source.contains("FigmaPhoneFrame {\n            onboardingContent\n        }"))
        XCTAssertFalse(source.contains("model.shouldShowConnectionLoadingSurface && inlineConnectingTransport == nil"))
        XCTAssertFalse(source.contains("private var connectionLoadingContent"))
        XCTAssertFalse(source.contains("statusText: model.connectionLoadingStatusText"))
        XCTAssertFalse(source.contains("deviceName: model.connectionLoadingDeviceTitle"))
        XCTAssertFalse(source.contains("shouldShowMirrorLoading"))
        XCTAssertFalse(source.contains("statusText: \"Reconnecting to\""))
        XCTAssertFalse(source.contains("deviceName: model.selectedDevice.name"))
    }

    func testConnectionChooserUsesTransportSpecificRowLoaders() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let viewSourceURL = packageRoot
            .appendingPathComponent("Sources/PhoneRelay/Views/FigmaMirrorExperienceView.swift")
        let viewSource = try String(contentsOf: viewSourceURL, encoding: .utf8)
        let modelSource = try SourceTestSupport.appModelImplementation()

        // A row stops spinning once the mirror is up.
        XCTAssertTrue(viewSource.contains("private var isUSBButtonBusy: Bool {\n        inlineConnectingTransport == .usb && !model.isMirroring\n    }"))
        XCTAssertTrue(viewSource.contains("private var isWirelessButtonBusy: Bool {\n        inlineConnectingTransport == .wifi && !model.isMirroring\n    }"))
        XCTAssertTrue(viewSource.contains("private var isChooserButtonDisabled: Bool"))
        XCTAssertTrue(viewSource.contains("isDisabled: isChooserButtonDisabled"))
        XCTAssertTrue(viewSource.contains("guard !isDisabled else { return }"))
        XCTAssertFalse(viewSource.contains(".disabled(isChooserButtonDisabled)"))
        XCTAssertTrue(viewSource.contains("inlineConnectingTransport == .usb"))
        XCTAssertTrue(viewSource.contains("inlineConnectingTransport == .wifi"))
        XCTAssertTrue(viewSource.contains("if connectionStep == .chooseMethod"))
        XCTAssertTrue(viewSource.contains("FigmaPhoneFrame {\n            onboardingContent\n        }"))
        XCTAssertFalse(viewSource.contains("model.shouldShowConnectionLoadingSurface && inlineConnectingTransport == nil"))
        XCTAssertTrue(viewSource.contains("isAvailable: effectiveUSBConnectionAvailable"))
        XCTAssertTrue(viewSource.contains("isAvailable: effectiveWiFiConnectionAvailable"))
        XCTAssertTrue(viewSource.contains("model.isMatchingLiveWirelessConnectionAvailable"))
        XCTAssertTrue(viewSource.contains("if effectiveWiFiConnectionAvailable"))
        XCTAssertTrue(viewSource.contains("network.localizedCaseInsensitiveContains(\"wireless\")"))
        XCTAssertTrue(viewSource.contains("Self.connectionOnlineGreen : .white"))
        XCTAssertTrue(viewSource.contains("model.connectViaAvailableWireless()"))
        // Tapping Wi-Fi hunts for a phone whose IP changed (108e5da5).
        XCTAssertTrue(modelSource.contains("allowAddressRecovery: true"))
        XCTAssertTrue(modelSource.contains("unavailableTitle: \"Wi-Fi unavailable\""))
        XCTAssertFalse(viewSource.contains("model.isManualUSBConnectDisabled"))
        // Per-row busy state now lives in the view as isUSBButtonBusy /
        // isWirelessButtonBusy (asserted above), not as model vars — the old
        // model.isConnectionChooser*RowBusy properties were removed.
        XCTAssertTrue(modelSource.contains("var isUSBConnectionAvailable"))
        XCTAssertTrue(modelSource.contains("var isWirelessConnectionAvailable"))
        XCTAssertTrue(modelSource.contains("var hasSavedWirelessConnection"))
        XCTAssertTrue(modelSource.contains("var hasVisibleSavedWirelessConnection"))
        XCTAssertTrue(modelSource.contains("keepConnectionChooserVisibleForNextMirrorLaunch = true"))
        XCTAssertTrue(modelSource.contains("inlineUntilConnected: Bool = false"))
    }

    @MainActor
    func testSavedWirelessReconnectRequiresVisibleWirelessTarget() {
        let explicitDeviceSetupRequiredDefaultsKey = "MirrorBehavior.explicitDeviceSetupRequired"
        let defaults = [UserDefaults.standard]
            + PairedPhoneStore.compatibilitySuites.compactMap { UserDefaults(suiteName: $0) }
        let previousExplicitSetupValues = defaults.map { $0.object(forKey: explicitDeviceSetupRequiredDefaultsKey) }
        defer {
            for (defaults, previousValue) in zip(defaults, previousExplicitSetupValues) {
                if let previousValue {
                    defaults.set(previousValue, forKey: explicitDeviceSetupRequiredDefaultsKey)
                } else {
                    defaults.removeObject(forKey: explicitDeviceSetupRequiredDefaultsKey)
                }
            }
        }
        defaults.forEach { $0.removeObject(forKey: explicitDeviceSetupRequiredDefaultsKey) }

        let record = PairedPhoneRecord(
            id: "saved-pixel",
            displayName: "Pixel",
            model: "Pixel",
            lastAddress: "192.168.50.44:5555",
            adbSerial: "RFCT10ZLTAJ",
            firstPaired: Date(timeIntervalSince1970: 100),
            lastConnected: Date(timeIntervalSince1970: 200),
            wifiAddress: "192.168.50.44:5555"
        )
        let model = AppModel(startBackgroundServices: false, pairedPhones: [record])
        model.legacyWirelessCompatibilityEnabled = false
        defer { UserDefaults.standard.removeObject(forKey: AppModel.legacyWirelessCompatibilityDefaultsKey) }

        XCTAssertTrue(model.hasSavedWirelessConnection)
        XCTAssertFalse(model.isWirelessConnectionAvailable)
        XCTAssertFalse(model.hasVisibleSavedWirelessConnection)

        model.setDiscoveredPhonesForTesting([
            DiscoveredPhone(
                id: "adb-pixel",
                address: "192.168.50.44:5555",
                kind: .legacyTCPIP,
                lastSeen: Date(timeIntervalSince1970: 300)
            )
        ])

        XCTAssertFalse(model.isWirelessConnectionAvailable)
        XCTAssertFalse(model.hasVisibleSavedWirelessConnection)

        model.legacyWirelessCompatibilityEnabled = true
        defer { UserDefaults.standard.removeObject(forKey: AppModel.legacyWirelessCompatibilityDefaultsKey) }
        XCTAssertTrue(model.isWirelessConnectionAvailable)
        XCTAssertTrue(model.hasVisibleSavedWirelessConnection)
    }

    func testConnectionStatusPillStaysOutsidePageTransition() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = packageRoot
            .appendingPathComponent("Sources/PhoneRelay/Views/FigmaMirrorExperienceView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        let onboardingStart = try XCTUnwrap(source.range(of: "private var onboardingContent: some View {"))
        let choiceStart = try XCTUnwrap(source.range(of: "private func connectionChoiceScreen"))
        let wirelessStart = try XCTUnwrap(source.range(of: "private func wirelessPairingScreen"))
        let navigateStart = try XCTUnwrap(source.range(of: "private func navigate"))
        let onboardingBody = String(source[onboardingStart.lowerBound..<choiceStart.lowerBound])
        let choiceBody = String(source[choiceStart.lowerBound..<wirelessStart.lowerBound])
        let wirelessBody = String(source[wirelessStart.lowerBound..<navigateStart.lowerBound])

        XCTAssertTrue(onboardingBody.contains("bottomStatusPill(width: contentWidth, scale: scale)"))
        XCTAssertTrue(onboardingBody.contains("transaction.animation = nil"))
        XCTAssertFalse(choiceBody.contains("bottomStatusPill(width: width, scale: scale)"))
        XCTAssertFalse(wirelessBody.contains("bottomStatusPill(width: width, scale: scale)"))
        XCTAssertFalse(wirelessBody.contains("shouldShowDevicePill"))
    }

    func testConnectionChoiceRowsShowReadySubtitlesWhenRoutesAreAvailable() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = packageRoot
            .appendingPathComponent("Sources/PhoneRelay/Views/FigmaMirrorExperienceView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        XCTAssertTrue(source.contains("private var usbChoiceSubtitle: String"))
        XCTAssertTrue(source.contains("if effectiveUSBConnectionAvailable"))
        XCTAssertTrue(source.contains("return \"Phone connected by cable.\""))
        XCTAssertTrue(source.contains("private var wifiChoiceSubtitle: String"))
        XCTAssertTrue(source.contains("effectiveWiFiConnectionAvailable"))
        XCTAssertTrue(source.contains("\"Phone found on Wi-Fi.\""))
        XCTAssertTrue(source.contains("\"Enter an IP address or pair with QR.\""))
        // The separate "Enter IP address" link was removed in 0a8341e; manual
        // IP entry lives behind "Connect with Wi-Fi".
        XCTAssertFalse(source.contains("Text(\"Enter IP address\")"))
        XCTAssertFalse(source.contains("if !model.isFirstTimeUSBSetup || effectiveWiFiConnectionAvailable"))
        XCTAssertTrue(source.contains("title: \"Connect with Wi-Fi\""))
        XCTAssertTrue(source.contains("model.connectViaAvailableWireless()"))
    }

    func testBottomStatusPillShowsCombinedTransportAvailabilityInline() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = packageRoot
            .appendingPathComponent("Sources/PhoneRelay/Views/FigmaMirrorExperienceView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        let pillStart = try XCTUnwrap(source.range(of: "private func bottomStatusPill"))
        let manualADBStart = try XCTUnwrap(source.range(of: "private func manualADBTargetRow"))
        let pillBody = String(source[pillStart.lowerBound..<manualADBStart.lowerBound])

        XCTAssertTrue(pillBody.contains("let visibleTransportLabel = transportLabel"))
        XCTAssertTrue(pillBody.contains("model.isAutoReconnectSuppressedForManualDisconnect ? \"Available via\" : \"Online via\""))
    }

    func testConnectionChromeRevealOrdersParentWindowWithToolbar() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = packageRoot
            .appendingPathComponent("Sources/PhoneRelay/App/RootView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        let revealStart = try XCTUnwrap(source.range(of: "private func setChromeVisible(_ visible: Bool)"))
        let hideStart = try XCTUnwrap(source.range(of: "private func hideChromeImmediately"))
        let revealBody = String(source[revealStart.lowerBound..<hideStart.lowerBound])
        let parentOrder = try XCTUnwrap(revealBody.range(of: "parentWindow?.orderFront(nil)"))
        let toolbarOrder = try XCTUnwrap(revealBody.range(of: "toolbarWindow.orderFront(nil)"))

        XCTAssertLessThan(parentOrder.lowerBound, toolbarOrder.lowerBound)
    }

    func testConnectionPinningVisibleChromeKeepsParentWindowOrdered() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = packageRoot
            .appendingPathComponent("Sources/PhoneRelay/App/RootView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        let levelStart = try XCTUnwrap(source.range(of: "private func applyAlwaysOnTop(_ enabled: Bool)"))
        let observersStart = try XCTUnwrap(source.range(of: "private func installWindowObservers"))
        let levelBody = String(source[levelStart.lowerBound..<observersStart.lowerBound])

        XCTAssertTrue(levelBody.contains("if enabled && chromeVisible && !isMirroring"))
        XCTAssertTrue(levelBody.contains("parentWindow?.orderFront(nil)"))
    }

    @MainActor
    func testFloatingToolbarWindowCanBecomeKeyWithoutBecomingMain() {
        let toolbar = MirrorToolbarWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: 320,
                height: MirrorContentWindowController.toolbarBarHeight
            ),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        XCTAssertTrue(toolbar.canBecomeKey)
        XCTAssertFalse(toolbar.canBecomeMain)
    }

    @MainActor
    func testMirrorRenderViewLetsCommandShortcutsReachAppMenu() throws {
        let renderView = MirrorRenderView()
        var forwardedEvents = 0
        renderView.onKeyEvent = { _ in forwardedEvents += 1 }

        let commandQ = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "q",
            charactersIgnoringModifiers: "q",
            isARepeat: false,
            keyCode: 12
        ))

        XCTAssertFalse(renderView.performKeyEquivalent(with: commandQ))
        XCTAssertEqual(forwardedEvents, 0)
    }

    @MainActor
    func testMirrorRenderViewForwardsCommandASelectAllToPhone() throws {
        let renderView = MirrorRenderView()
        var forwardedEvents = 0
        renderView.onKeyEvent = { _ in forwardedEvents += 1 }

        let commandA = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))

        XCTAssertTrue(renderView.performKeyEquivalent(with: commandA))
        XCTAssertEqual(forwardedEvents, 1)
        XCTAssertTrue(MirrorSession.isSelectAllShortcut(commandA))
        XCTAssertEqual(MirrorSession.androidCommandShortcutKey(for: commandA), .a)
    }

    @MainActor
    func testMirrorRenderViewForwardsCommandXCutToPhone() throws {
        let renderView = MirrorRenderView()
        var forwardedEvents = 0
        renderView.onKeyEvent = { _ in forwardedEvents += 1 }

        let commandX = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "x",
            charactersIgnoringModifiers: "x",
            isARepeat: false,
            keyCode: 7
        ))

        XCTAssertTrue(renderView.performKeyEquivalent(with: commandX))
        XCTAssertEqual(forwardedEvents, 1)
        XCTAssertEqual(MirrorSession.androidCommandShortcutKey(for: commandX), .x)
    }

    @MainActor
    func testMirrorRenderViewForwardsCommandVPasteToPhone() throws {
        let renderView = MirrorRenderView()
        var forwardedEvents = 0
        renderView.onKeyEvent = { _ in forwardedEvents += 1 }

        let commandV = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "v",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: 9
        ))

        XCTAssertTrue(renderView.performKeyEquivalent(with: commandV))
        XCTAssertEqual(forwardedEvents, 1)
        XCTAssertNil(MirrorSession.androidCommandShortcutKey(for: commandV))
    }

    func testCommandVPasteDoesNotAlsoInjectAndroidControlV() throws {
        let source = try String(contentsOfFile: "Sources/PhoneRelay/Mirror/MirrorSession.swift", encoding: .utf8)

        XCTAssertFalse(
            source.contains("sendControlKeyEvent(.v)"),
            "Command-V already sends SET_CLIPBOARD with paste=true; adding Android Ctrl+V duplicates paste in fields that honor both paths."
        )
    }

    @MainActor
    func testMirrorRenderViewForwardsCommandEnterToPhone() throws {
        let renderView = MirrorRenderView()
        var forwardedEvents = 0
        renderView.onKeyEvent = { _ in forwardedEvents += 1 }

        let commandEnter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 0x24
        ))

        XCTAssertTrue(renderView.performKeyEquivalent(with: commandEnter))
        XCTAssertEqual(forwardedEvents, 1)
        XCTAssertTrue(MirrorSession.isEnterKey(commandEnter))
    }

    @MainActor
    func testMirrorSessionDoesNotTreatControlAAsSelectAllShortcut() throws {
        let controlA = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .control,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1}",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))

        XCTAssertFalse(MirrorSession.isSelectAllShortcut(controlA))
        XCTAssertNil(MirrorSession.androidCommandShortcutKey(for: controlA))
    }

    func testMirrorAudioIsSupportedForWirelessADBSerials() {
        XCTAssertTrue(MirrorSession.supportsMirrorAudio(serial: "192.0.2.51:5555"))
    }

    func testMirrorRenderVideoLayerStaysCenteredInBounds() {
        let frame = MirrorRenderView.videoFrame(for: CGRect(x: 0, y: 0, width: 400, height: 900))

        XCTAssertEqual(frame.minX, 0)
        XCTAssertEqual(frame.width, 400)
        XCTAssertEqual(frame.height, 900)
    }

    @MainActor
    func testNativeMirrorWindowDoesNotExposeEdgeResizeHandles() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)

        XCTAssertFalse(window.styleMask.contains(.resizable))
    }

    @MainActor
    func testHostedMirrorReplacesAndRestoresConnectionContentView() throws {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 850),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let connectionContentView = NSView(frame: hostWindow.contentView?.bounds ?? .zero)
        hostWindow.contentView = connectionContentView
        let session = MirrorSession(model: model, serial: nil, hostWindow: hostWindow)
        let controller = MirrorContentWindowController(
            model: model,
            session: session,
            hostWindow: hostWindow
        )

        XCTAssertTrue(controller.isUsingHostedWindow)
        XCTAssertTrue(hostWindow.contentView is MirrorRootView)
        XCTAssertFalse(hostWindow.contentView === connectionContentView)

        controller.dismissPresentation()

        XCTAssertTrue(hostWindow.contentView === connectionContentView)
    }

    @MainActor
    func testNativeMirrorShellLetsPhonePixelsFillToTopEdge() {
        XCTAssertEqual(MirrorContentWindowController.screenLeftInset, 0)
        XCTAssertEqual(MirrorContentWindowController.screenRightInset, 0)
        // The toolbar overlays the mirror, so no top band is reserved — the
        // render fills the window to the top edge and there is no chrome strip.
        XCTAssertEqual(MirrorContentWindowController.visibleChromeRenderTopInset, 0)
        // The overlay still uses the standard titlebar height when revealed.
        XCTAssertEqual(MirrorContentWindowController.chromeHeight, 28)
        XCTAssertEqual(MirrorContentWindowController.screenBottomInset, 0)
    }

    @MainActor
    func testNativeMirrorShellCentersInsideVisibleFrame() {
        let frame = MirrorContentWindowController.centeredFrame(
            size: NSSize(width: 514, height: 1148),
            in: NSRect(x: 120, y: 40, width: 1440, height: 860)
        )

        XCTAssertEqual(frame.midX, 840, accuracy: 0.001)
        XCTAssertEqual(frame.midY, 470, accuracy: 0.001)
    }

    @MainActor
    func testNativeMirrorLaunchFramePreservesDraggedCenterWhenStreamLoads() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let draggedStageFrame = NSRect(x: 128, y: 176, width: 395, height: 860)
        let controller = MirrorContentWindowController(
            model: model,
            session: session,
            launchFrame: draggedStageFrame
        )

        controller.show()
        controller.setStreamSize(width: 738, height: 1600)

        let window = try XCTUnwrap(controller.window)
        XCTAssertEqual(window.frame.midX, draggedStageFrame.midX, accuracy: 0.5)
        XCTAssertEqual(window.frame.midY, draggedStageFrame.midY, accuracy: 0.5)
        XCTAssertNotEqual(window.frame.size, draggedStageFrame.size)
    }

    @MainActor
    func testNativeMirrorShellWrapsPhonePixelsBelowTopChromeBand() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.setStreamSize(width: 738, height: 1600)
        let window = try XCTUnwrap(controller.window)
        let rootView = try XCTUnwrap(window.contentView as? MirrorRootView)

        rootView.layoutSubtreeIfNeeded()

        let toolbarHeight = controller.renderTopInsetForTesting
        XCTAssertEqual(controller.renderView.frame.minX, 0, accuracy: 0.001)
        XCTAssertEqual(rootView.bounds.maxX - controller.renderView.frame.maxX, 0, accuracy: 0.001)
        XCTAssertEqual(controller.renderView.frame.minY, 0, accuracy: 0.001)
        XCTAssertEqual(
            rootView.bounds.maxY - controller.renderView.frame.maxY,
            toolbarHeight,
            accuracy: 0.5
        )

        XCTAssertEqual(rootView.bounds.width, controller.renderView.frame.width, accuracy: 0.001)
        XCTAssertEqual(
            rootView.bounds.height,
            controller.renderView.frame.height + toolbarHeight,
            accuracy: 0.5
        )

        let fittedVideo = MirrorRenderView.fittedVideoRect(
            for: CGSize(width: 738, height: 1600),
            in: controller.renderView.bounds
        )
        XCTAssertEqual(fittedVideo.width, controller.renderView.bounds.width, accuracy: 0.5)
        XCTAssertEqual(fittedVideo.height, controller.renderView.bounds.height, accuracy: 1)
    }

    @MainActor
    func testNativeMirrorShellSizeWrapsActualStreamWithoutFixedWidthOrHeight() {
        let visibleFrame = NSRect(x: 0, y: 0, width: 1000, height: 1200)
        let streamSize = NSSize(width: 738, height: 1600)

        let shellSize = MirrorContentWindowController.wrappedShellSize(
            for: streamSize,
            visibleFrame: visibleFrame,
            screenMargin: 80
        )
        let maxShellHeight = visibleFrame.height - 80
        let maxMirrorHeight = maxShellHeight - MirrorContentWindowController.visibleChromeRenderTopInset
        let expectedMirrorWidth = maxMirrorHeight * streamSize.width / streamSize.height

        XCTAssertEqual(shellSize.width, expectedMirrorWidth, accuracy: 0.001)
        XCTAssertEqual(shellSize.height, maxShellHeight, accuracy: 0.001)
    }

    @MainActor
    func testNativeMirrorShellDoesNotUpscaleSmallStreamsToFixedMinimum() {
        let shellSize = MirrorContentWindowController.wrappedShellSize(
            for: NSSize(width: 120, height: 240),
            visibleFrame: NSRect(x: 0, y: 0, width: 1000, height: 1200),
            screenMargin: 80
        )

        XCTAssertEqual(shellSize.width, 120)
        XCTAssertEqual(
            shellSize.height,
            240 + MirrorContentWindowController.visibleChromeRenderTopInset
        )
    }

    @MainActor
    func testBlankNativeMirrorUsesDefaultPhoneAspectBeforeStreamHeader() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)
        let defaultAspect = CGFloat(1080) / CGFloat(2340)
        let verticalShellInset = MirrorContentWindowController.visibleChromeRenderTopInset
        let horizontalShellInset: CGFloat = 0

        let initialRatio = window.contentAspectRatio.width / window.contentAspectRatio.height
        let constrained = controller.windowWillResize(
            window,
            to: NSSize(width: 657, height: 900)
        )

        XCTAssertEqual(initialRatio, window.frame.width / window.frame.height, accuracy: 0.002)
        XCTAssertEqual(constrained.width, 657)
        XCTAssertEqual(
            constrained.height,
            (657 - horizontalShellInset) / defaultAspect + verticalShellInset,
            accuracy: 0.001
        )
    }

    @MainActor
    func testBlankNativeMirrorStartsAtInitialScreenHeightRatio() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 390, height: 850)
        let maximumHeightBasis = MirrorContentWindowController.resolutionHeight(
            for: NSScreen.main,
            fallbackVisibleFrame: visibleFrame
        )
        let fullDefaultSize = MirrorContentWindowController.wrappedShellSize(
            for: MirrorContentWindowController.defaultMirrorSize,
            visibleFrame: NSRect(
                x: visibleFrame.minX,
                y: visibleFrame.minY,
                width: visibleFrame.width,
                height: maximumHeightBasis
            )
        )
        let initialSize = MirrorContentWindowController.initialWrappedShellSize(
            for: MirrorContentWindowController.defaultMirrorSize,
            visibleFrame: visibleFrame,
            maximumHeightBasis: maximumHeightBasis
        )
        let topChromeInset = MirrorContentWindowController.visibleChromeRenderTopInset
        let targetHeight = min(
            maximumHeightBasis * MirrorContentWindowController.initialScreenHeightRatio,
            fullDefaultSize.height
        )
        let targetScreenHeight = targetHeight - topChromeInset

        XCTAssertEqual(window.frame.width, initialSize.width, accuracy: 1)
        XCTAssertEqual(window.frame.height, initialSize.height, accuracy: 1)
        XCTAssertEqual(
            initialSize.width,
            targetScreenHeight * MirrorContentWindowController.defaultMirrorAspect
                * MirrorContentWindowController.initialMirrorScale,
            accuracy: 0.001
        )
        XCTAssertEqual(
            initialSize.height - topChromeInset,
            targetScreenHeight * MirrorContentWindowController.initialMirrorScale,
            accuracy: 0.001
        )
    }

    @MainActor
    func testNativeMirrorStreamStartsAtInitialScreenHeightRatio() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.setStreamSize(width: 1080, height: 2340)
        let window = try XCTUnwrap(controller.window)
        let visibleFrame = window.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 390, height: 850)
        let fullStreamSize = MirrorContentWindowController.wrappedShellSize(
            for: NSSize(width: 1080, height: 2340),
            visibleFrame: visibleFrame
        )
        let initialStreamSize = MirrorContentWindowController.initialWrappedShellSize(
            for: NSSize(width: 1080, height: 2340),
            visibleFrame: visibleFrame
        )
        let topChromeInset = MirrorContentWindowController.visibleChromeRenderTopInset
        let targetHeight = min(
            visibleFrame.height * MirrorContentWindowController.initialScreenHeightRatio,
            fullStreamSize.height
        )
        let targetScreenHeight = targetHeight - topChromeInset

        XCTAssertGreaterThanOrEqual(window.frame.width, initialStreamSize.width)
        XCTAssertEqual(
            initialStreamSize.width,
            targetScreenHeight * (1080.0 / 2340.0) * MirrorContentWindowController.initialMirrorScale,
            accuracy: 0.001
        )
        XCTAssertEqual(
            initialStreamSize.height - topChromeInset,
            targetScreenHeight * MirrorContentWindowController.initialMirrorScale,
            accuracy: 0.001
        )

        let rootView = try XCTUnwrap(window.contentView as? MirrorRootView)
        rootView.layoutSubtreeIfNeeded()
        let fittedVideo = MirrorRenderView.fittedVideoRect(
            for: CGSize(width: 1080, height: 2340),
            in: controller.renderView.bounds
        )
        XCTAssertEqual(fittedVideo.width, controller.renderView.bounds.width, accuracy: 1)
        XCTAssertEqual(fittedVideo.height, controller.renderView.bounds.height, accuracy: 1)
    }

    @MainActor
    func testNativeMirrorResizePreservesStreamAspectToAvoidTopBottomBands() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.setStreamSize(width: 1080, height: 2340)
        let window = try XCTUnwrap(controller.window)
        let verticalShellInset = MirrorContentWindowController.visibleChromeRenderTopInset
        let horizontalShellInset: CGFloat = 0

        let constrained = controller.windowWillResize(
            window,
            to: NSSize(width: 657, height: 1446)
        )
        let fitted = MirrorRenderView.fittedVideoRect(
            for: CGSize(width: 1080, height: 2340),
            in: CGRect(
                x: 0,
                y: 0,
                width: constrained.width - horizontalShellInset,
                height: constrained.height - verticalShellInset
            )
        )

        XCTAssertEqual(constrained.width, 657)
        XCTAssertEqual(
            constrained.height,
            (657 - horizontalShellInset) / (1080.0 / 2340.0) + verticalShellInset,
            accuracy: 0.001
        )
        XCTAssertEqual(fitted.minY, 0, accuracy: 0.001)
        XCTAssertEqual(
            fitted.height,
            constrained.height - verticalShellInset,
            accuracy: 0.001
        )
    }

    @MainActor
    func testNativeMirrorWindowHonorsMinimumSizeAndCapsAtScreenHeightPercentage() {
        let limits = MirrorContentWindowController.sizeLimits(
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 1000),
            aspect: 1080.0 / 2340.0,
            chromeHeight: 0
        )

        XCTAssertEqual(limits.min.height, AppModel.minimumConnectionWindowSize.height, accuracy: 0.001)
        XCTAssertEqual(limits.max.height, 900, accuracy: 0.001)
        XCTAssertEqual(
            limits.min.width,
            AppModel.minimumConnectionWindowSize.height * (1080.0 / 2340.0),
            accuracy: 0.001
        )
        XCTAssertEqual(limits.max.width, 900 * (1080.0 / 2340.0), accuracy: 0.001)
    }

    @MainActor
    func testNativeMirrorWindowMaxWidthAccountsForScaledToolbarHeight() {
        let aspect = 1080.0 / 2340.0
        let limits = MirrorContentWindowController.sizeLimits(
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 1000),
            aspect: aspect,
            chromeHeight: MirrorContentWindowController.chromeHeight
        )

        XCTAssertEqual(
            limits.max.width,
            (900 - MirrorContentWindowController.maximumChromeHeight) * aspect,
            accuracy: 0.001
        )
    }

    @MainActor
    func testNativeMirrorResizeImmediatelyUpdatesVideoLayerFrame() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.setStreamSize(width: 1080, height: 2340)
        let window = try XCTUnwrap(controller.window)
        let verticalShellInset = MirrorContentWindowController.visibleChromeRenderTopInset
        let horizontalShellInset: CGFloat = 0
        let contentWidth = CGFloat(657) - horizontalShellInset
        let contentHeight = contentWidth / (1080.0 / 2340.0)

        window.setFrame(
            NSRect(
                x: 0,
                y: 0,
                width: 657,
                height: contentHeight + verticalShellInset
            ),
            display: true
        )
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))

        XCTAssertEqual(controller.renderView.sampleBufferDisplayLayer.frame.minX, 0, accuracy: 0.001)
        XCTAssertEqual(controller.renderView.sampleBufferDisplayLayer.frame.width, controller.renderView.bounds.width, accuracy: 0.001)
        XCTAssertEqual(
            controller.renderView.sampleBufferDisplayLayer.frame.height,
            controller.renderView.bounds.height,
            accuracy: 0.001
        )
    }

    @MainActor
    func testOverlayChromeDoesNotReserveMirrorLayoutSpace() {
        // The hover toolbar overlays the mirror rather than reserving a band,
        // so it adds zero top inset to the rendered phone pixels.
        XCTAssertEqual(MirrorContentWindowController.visibleChromeRenderTopInset, 0)
    }

    @MainActor
    func testTopToolbarStaysHiddenWhenChromeIsNotHovered() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)

        // Pointer over the phone (not the zone above) → the floating toolbar is
        // hidden and the render fills the window to the top edge (no band).
        controller.simulateRevealZoneHover(false)

        XCTAssertFalse(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.isChromeBarHiddenForTesting)
        XCTAssertFalse(controller.isChromeBarBackgroundVisibleForTesting)
        XCTAssertEqual(controller.renderTopInsetForTesting, 0, accuracy: 0.001)
    }

    @MainActor
    func testToolbarChromeSpacingKeepsPinnedActionIconsAndReadableTitle() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.setStreamSize(width: 1080, height: 2340)
        let window = try XCTUnwrap(controller.window)
        let chromeBar = controller.chromeBarForTesting

        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true, animate: false)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        XCTAssertEqual(chromeBar.horizontalPaddingForTesting, 4, accuracy: 0.001)
        XCTAssertEqual(chromeBar.trafficLightLeadingPaddingForTesting, 12, accuracy: 0.001)
        XCTAssertEqual(chromeBar.titleLeadingAfterTrafficLightsForTesting, 12, accuracy: 0.001)
        XCTAssertEqual(chromeBar.titleLineBreakModeForTesting, .byTruncatingTail)
        XCTAssertEqual(chromeBar.titleMaximumNumberOfLinesForTesting, 1)
        XCTAssertEqual(chromeBar.trailingActionsPaddingForTesting, 4, accuracy: 0.001)
        XCTAssertEqual(chromeBar.trailingActionsSpacingForTesting, 0, accuracy: 0.001)
        XCTAssertEqual(MirrorChromeOutlineButton.touchWidth, 34, accuracy: 0.001)
        XCTAssertEqual(MirrorChromeOutlineButton.touchHeight, 30, accuracy: 0.001)
        XCTAssertEqual(MirrorChromeOutlineButton.visualIconSize, 18, accuracy: 0.001)
        XCTAssertEqual(MirrorChromeOutlineButton.symbolPointSize, 14, accuracy: 0.001)
        chromeBar.setAlwaysOnTopEnabled(false)
        XCTAssertEqual(chromeBar.alwaysOnTopIconNameForTesting, "pin.fill")
        chromeBar.setAlwaysOnTopEnabled(true)
        XCTAssertEqual(chromeBar.alwaysOnTopIconNameForTesting, "pin.slash.fill")
        XCTAssertEqual(chromeBar.recentAppsIconNameForTesting, "folder.fill")
        XCTAssertEqual(
            chromeBar.rightActionHoverCornerRadiiForTesting,
            [6, 6, 6, 18],
            "The pin action should keep compact corners; only the rightmost action should use a full trailing pill cap."
        )
        XCTAssertEqual(
            chromeBar.rightActionHoverLeadingCornerRadiiForTesting.map { $0 ?? MirrorChromeOutlineButton.defaultHoverCornerRadius },
            [6, 6, 6, 6],
            "The pin action should not get a full leading pill cap."
        )
        XCTAssertEqual(
            chromeBar.rightActionHoverHeightsForTesting,
            [30, 30, 30, 30],
            "The hover background must stay at the fixed action-button height."
        )
        XCTAssertEqual(
            chromeBar.rightActionHoverRoundedCornersForTesting,
            [
                [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner],
                [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner],
                [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner],
                [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner],
            ]
        )
        XCTAssertEqual(
            MirrorChromeOutlineButton.touchWidth + chromeBar.trailingActionsSpacingForTesting,
            34,
            accuracy: 0.001,
            "The right-side icon center spacing must stay at the old 28pt button + 6pt gap distance."
        )

        window.setFrame(NSRect(origin: window.frame.origin, size: window.maxSize), display: true, animate: false)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        XCTAssertEqual(chromeBar.horizontalPaddingForTesting, 4, accuracy: 0.001)
        XCTAssertEqual(chromeBar.trafficLightLeadingPaddingForTesting, 12, accuracy: 0.001)
        XCTAssertEqual(chromeBar.titleLeadingAfterTrafficLightsForTesting, 12, accuracy: 0.001)
        XCTAssertEqual(chromeBar.titleLineBreakModeForTesting, .byTruncatingTail)
        XCTAssertEqual(chromeBar.titleMaximumNumberOfLinesForTesting, 1)
        XCTAssertEqual(chromeBar.trailingActionsPaddingForTesting, 4, accuracy: 0.001)
        XCTAssertEqual(chromeBar.trailingActionsSpacingForTesting, 0, accuracy: 0.001)
    }

    @MainActor
    func testRecordingToolbarShowsTimerPillAndOnlyHomeAction() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let chromeBar = controller.chromeBarForTesting

        chromeBar.setControlsVisible(true)
        chromeBar.setRecordingActive(false)
        XCTAssertEqual(chromeBar.rightActionVisibilityForTesting, [true, true, false, true, true])

        chromeBar.setRecordingActive(true)
        XCTAssertEqual(
            chromeBar.rightActionVisibilityForTesting,
            [false, false, true, false, true],
            "Recording mode should hide pin, screenshot, and recents while keeping the timer pill and Home."
        )
        XCTAssertEqual(
            chromeBar.rightActionHoverCornerRadiiForTesting,
            [6, 6, 6, 18],
            "When recording, Home becomes the visible trailing action and should get the rounded right hover cap."
        )
        XCTAssertEqual(
            chromeBar.rightActionHoverLeadingCornerRadiiForTesting.map { $0 ?? MirrorChromeOutlineButton.defaultHoverCornerRadius },
            [6, 6, 6, 6],
            "Recording mode should only round Home's right side, not its leading side."
        )
        XCTAssertTrue(chromeBar.isRecordingPillVisibleForTesting)
        XCTAssertEqual(chromeBar.recordingPillTextForTesting, "00:00")

        chromeBar.setRecordingActive(false)
        XCTAssertEqual(chromeBar.rightActionHoverCornerRadiiForTesting, [6, 6, 6, 18])

        chromeBar.setRecordingActive(true)
        chromeBar.setControlsVisible(false)
        XCTAssertEqual(chromeBar.rightActionVisibilityForTesting, [false, false, false, false, false])
    }

    @MainActor
    func testPinnedOnlyToolbarShowsPinAsRoundedRightmostAction() {
        let chromeBar = MirrorChromeBar()

        chromeBar.setControlsVisible(true)
        chromeBar.setTrailingActionsMode(.alwaysOnTopOnly)

        XCTAssertEqual(
            chromeBar.rightActionVisibilityForTesting,
            [true, false, false, false, false],
            "Onboarding and connecting chrome should show only the pin action on the right."
        )
        XCTAssertEqual(
            chromeBar.rightActionHoverCornerRadiiForTesting,
            [18, 6, 6, 6],
            "When the pin is the rightmost visible action, its hover background should carry the rounded right cap."
        )
        XCTAssertEqual(
            chromeBar.rightActionHoverLeadingCornerRadiiForTesting.map { $0 ?? MirrorChromeOutlineButton.defaultHoverCornerRadius },
            [6, 6, 6, 6],
            "The rightmost hover cap should round the trailing side without changing the leading side."
        )
    }

    @MainActor
    func testConnectionWindowChromeAppliesAlwaysOnTopLevel() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let key = "MirrorBehavior.alwaysOnTopEnabled"
        let previousValue = defaults.object(forKey: key)
        defer {
            if let previousValue {
                defaults.set(previousValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }

        defaults.set(false, forKey: key)
        let model = AppModel(startBackgroundServices: false)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 850),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let coordinator = WindowRegistrationView.Coordinator()
        defer {
            coordinator.uninstall()
            window.orderOut(nil)
        }

        coordinator.installOrUpdate(parent: window, model: model)
        let toolbar = try XCTUnwrap(window.childWindows?.first)
        toolbar.isReleasedWhenClosed = false

        XCTAssertEqual(window.level, .normal)
        XCTAssertEqual(toolbar.level, .normal)

        model.toggleMirrorAlwaysOnTop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(window.level, .floating)
        XCTAssertEqual(toolbar.level, .floating)

        model.toggleMirrorAlwaysOnTop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(window.level, .normal)
        XCTAssertEqual(toolbar.level, .normal)
    }

    @MainActor
    func testRecordingPillCanTriggerStopRecordingAction() throws {
        let chromeBar = MirrorChromeBar()
        var didStopRecording = false
        chromeBar.configure(
            deviceName: "SM S906B",
            onHome: {},
            onRecentApps: {},
            onPhoneFiles: {},
            onScreenshot: {},
            onStopRecording: { didStopRecording = true }
        )

        chromeBar.triggerRecordingPillForTesting()

        XCTAssertTrue(didStopRecording)
    }

    @MainActor
    func testDoubleClickingHomeTriggersRecentAppsWithoutDelayingFirstHomeClick() {
        let chromeBar = MirrorChromeBar()
        var actions: [String] = []
        chromeBar.configure(
            deviceName: "SM S906B",
            onHome: { actions.append("home") },
            onRecentApps: { actions.append("recentApps") },
            onPhoneFiles: {},
            onScreenshot: {},
            onStopRecording: {}
        )

        chromeBar.triggerHomeForTesting(clickCount: 1)
        XCTAssertEqual(actions, ["home"], "A single click must still register immediately.")

        chromeBar.triggerHomeForTesting(clickCount: 2)
        XCTAssertEqual(actions, ["home", "recentApps"], "The second click must bypass Home's debounce and open recent apps.")
    }

    @MainActor
    func testTrafficLightDotsUseNativeSizeWithPaddedHoverGlyphs() {
        XCTAssertEqual(MirrorTrafficLightButton.dotDiameter, 14.4, accuracy: 0.001)
        XCTAssertEqual(MirrorTrafficLightButton.glyphCanvasDiameter, 12, accuracy: 0.001)
        XCTAssertEqual(MirrorTrafficLightButton.glyphStrokeWidth, 2.55, accuracy: 0.001)
        XCTAssertEqual(MirrorTrafficLightButton.glyphInset, 3.7, accuracy: 0.001)
        XCTAssertEqual(MirrorTrafficLightButton.minimizeGlyphInset, 3.4, accuracy: 0.001)
        XCTAssertEqual(MirrorTrafficLightButton.zoomGlyphInset, 3.35, accuracy: 0.001)
        XCTAssertGreaterThan(
            MirrorTrafficLightButton.zoomGlyphInset * 2,
            6,
            "Keep visible color padding around each hover glyph inside the traffic-light dot."
        )
    }

    @MainActor
    func testTrafficLightHoverGlyphDoesNotStealButtonHitTesting() {
        let button = MirrorTrafficLightButton(kind: .close)
        button.frame = NSRect(
            x: 0,
            y: 0,
            width: MirrorTrafficLightButton.dotDiameter,
            height: MirrorTrafficLightButton.dotDiameter
        )
        button.layoutSubtreeIfNeeded()
        button.setSymbolVisible(true)

        let hitView = button.hitTest(NSPoint(x: button.bounds.midX, y: button.bounds.midY))

        XCTAssertTrue(hitView === button, "The decorative hover glyph must not intercept close/minimize/zoom clicks.")
    }

    @MainActor
    func testChromeActionIconDoesNotStealButtonHitTesting() {
        let button = MirrorChromeOutlineButton(
            symbol: "house.fill",
            accessibilityDescription: "Home"
        )
        button.frame = NSRect(
            x: 0,
            y: 0,
            width: MirrorChromeOutlineButton.touchWidth,
            height: MirrorChromeOutlineButton.touchHeight
        )
        button.layoutSubtreeIfNeeded()

        let hitView = button.hitTest(NSPoint(x: button.bounds.midX, y: button.bounds.midY))

        XCTAssertTrue(hitView === button, "Clicking the visible toolbar icon must trigger its containing action.")
    }

    @MainActor
    func testRecordingPillContentDoesNotStealButtonHitTesting() {
        let pill = MirrorRecordingStatusPill()
        pill.frame = NSRect(x: 0, y: 0, width: 62, height: 22)
        pill.layoutSubtreeIfNeeded()

        let hitView = pill.hitTest(NSPoint(x: pill.bounds.midX, y: pill.bounds.midY))

        XCTAssertTrue(hitView === pill, "Clicking the recording icon or timer must trigger the recording action.")
    }

    @MainActor
    func testFloatingToolbarUsesFixedBarHeightAndNeverInsetsRender() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.setStreamSize(width: 1080, height: 2340)
        let window = try XCTUnwrap(controller.window)
        let chromeBar = controller.chromeBarForTesting

        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true, animate: false)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        XCTAssertEqual(controller.chromeHeightForTesting, MirrorContentWindowController.toolbarBarHeight, accuracy: 0.001)
        XCTAssertEqual(
            chromeBar.backgroundCornerRadiusForTesting,
            MirrorContentWindowController.toolbarBarHeight / 2,
            accuracy: 0.001
        )
        XCTAssertEqual(controller.renderTopInsetForTesting, 0, accuracy: 0.001)

        window.setFrame(NSRect(origin: window.frame.origin, size: window.maxSize), display: true, animate: false)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        // Fixed-height floating bar — it does not grow with the window, and it
        // never reserves a top band in the mirror.
        XCTAssertEqual(controller.chromeHeightForTesting, MirrorContentWindowController.toolbarBarHeight, accuracy: 0.001)
        XCTAssertEqual(controller.renderTopInsetForTesting, 0, accuracy: 0.001)
    }

    @MainActor
    func testCenteredScaleKeepsWindowAnchorAtCenter() {
        let original = NSRect(x: 100, y: 200, width: 400, height: 900)
        let scaled = MirrorContentWindowController.scaledFrame(
            from: original,
            scale: 1.10,
            aspect: 400.0 / 900.0,
            chromeHeight: 0,
            minHeight: 300,
            maxHeight: 1200
        )

        XCTAssertEqual(scaled.midX, original.midX, accuracy: 0.001)
        XCTAssertEqual(scaled.midY, original.midY, accuracy: 0.001)
        XCTAssertEqual(scaled.width, 440, accuracy: 0.001)
        XCTAssertEqual(scaled.height, 990, accuracy: 0.001)
    }

    @MainActor
    func testCenteredScaleClampsToMinimumAndMaximumHeight() {
        let original = NSRect(x: 100, y: 200, width: 400, height: 900)

        let minimum = MirrorContentWindowController.scaledFrame(
            from: original,
            scale: 0.10,
            aspect: 400.0 / 900.0,
            chromeHeight: 0,
            minHeight: 300,
            maxHeight: 1200
        )
        let maximum = MirrorContentWindowController.scaledFrame(
            from: original,
            scale: 9.0,
            aspect: 400.0 / 900.0,
            chromeHeight: 0,
            minHeight: 300,
            maxHeight: 1200
        )

        XCTAssertEqual(minimum.width, 300 * (400.0 / 900.0), accuracy: 0.001)
        XCTAssertEqual(minimum.height, 300, accuracy: 0.001)
        XCTAssertEqual(minimum.midX, original.midX, accuracy: 0.001)
        XCTAssertEqual(minimum.midY, original.midY, accuracy: 0.001)
        XCTAssertEqual(maximum.width, 1200 * (400.0 / 900.0), accuracy: 0.001)
        XCTAssertEqual(maximum.height, 1200, accuracy: 0.001)
        XCTAssertEqual(maximum.midX, original.midX, accuracy: 0.001)
        XCTAssertEqual(maximum.midY, original.midY, accuracy: 0.001)
    }

    @MainActor
    func testCenteredScaleUsesMaximumToolbarHeightAtMaximumSize() {
        let aspect = 1080.0 / 2340.0
        let original = NSRect(x: 100, y: 200, width: 300, height: 700)
        let scaled = MirrorContentWindowController.scaledFrame(
            from: original,
            scale: 9.0,
            aspect: aspect,
            chromeHeight: MirrorContentWindowController.chromeHeight,
            minHeight: 450,
            maxHeight: 980
        )

        XCTAssertEqual(scaled.height, 980, accuracy: 0.001)
        XCTAssertEqual(
            scaled.width,
            (980 - MirrorContentWindowController.chromeHeight * 1.6) * aspect,
            accuracy: 0.001
        )
    }

    @MainActor
    func testChromeRevealDoesNotChangeMirrorWindowAspectContract() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.setStreamSize(width: 1080, height: 2340)
        let window = try XCTUnwrap(controller.window)
        let rootView = try XCTUnwrap(window.contentView)
        rootView.layoutSubtreeIfNeeded()

        let initialRatio = window.contentAspectRatio.width / window.contentAspectRatio.height
        let initialWindowFrame = window.frame
        let revealEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: NSPoint(
                x: window.frame.width / 2,
                y: window.frame.height - MirrorContentWindowController.chromeHeight / 2
            ),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ))

        rootView.mouseMoved(with: revealEvent)
        rootView.layoutSubtreeIfNeeded()

        let revealedRatio = window.contentAspectRatio.width / window.contentAspectRatio.height
        XCTAssertEqual(revealedRatio, initialRatio, accuracy: 0.001)
        XCTAssertEqual(window.frame.origin.x, initialWindowFrame.origin.x, accuracy: 0.001)
        XCTAssertEqual(window.frame.origin.y, initialWindowFrame.origin.y, accuracy: 0.001)
        XCTAssertEqual(window.frame.width, initialWindowFrame.width, accuracy: 0.001)
        XCTAssertEqual(window.frame.height, initialWindowFrame.height, accuracy: 0.001)
        XCTAssertEqual(controller.renderTopInsetForTesting, 0, accuracy: 0.001)
    }

    @MainActor
    func testFloatingToolbarRevealsFromZoneAboveWindow() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.show()
        try requireVisibleWindow(controller.window)
        controller.window?.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        controller.simulateRevealZoneHover(true)

        XCTAssertTrue(controller.isChromeVisibleForTesting)
        XCTAssertFalse(controller.isChromeBarHiddenForTesting)
        XCTAssertTrue(controller.isToolbarWindowVisibleForTesting)
        XCTAssertFalse(controller.toolbarIgnoresMouseEventsForTesting)
    }

    @MainActor
    func testFloatingToolbarStaysHiddenOverMirrorContent() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)

        // The pointer over the phone (not the zone above the window) keeps the
        // toolbar fully hidden.
        controller.simulateRevealZoneHover(false)

        XCTAssertFalse(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.isChromeBarHiddenForTesting)
        XCTAssertTrue(controller.toolbarIgnoresMouseEventsForTesting)
    }

    @MainActor
    func testFloatingToolbarHidesAfterPointerLeavesZone() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.show()
        try requireVisibleWindow(controller.window)

        controller.simulateRevealZoneHover(true)
        XCTAssertTrue(controller.isChromeVisibleForTesting)

        controller.simulateRevealZoneHover(false)

        XCTAssertFalse(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.isChromeBarHiddenForTesting)
        XCTAssertTrue(controller.toolbarIgnoresMouseEventsForTesting)
    }

    @MainActor
    func testFloatingToolbarUsesShortStandardHideAnimation() {
        XCTAssertEqual(MirrorContentWindowController.chromeHideDelay, 0.012, accuracy: 0.001)
        XCTAssertEqual(MirrorContentWindowController.chromeHideAnimationDuration, 0.18, accuracy: 0.001)
        XCTAssertEqual(MirrorContentWindowController.toolbarAnimationOffset, 6, accuracy: 0.001)
        XCTAssertEqual(MirrorChromeBar.barRevealDuration, 0.28, accuracy: 0.001)
        XCTAssertEqual(MirrorChromeBar.barHideDuration, 0.18, accuracy: 0.001)
    }

    @MainActor
    func testFloatingToolbarOrdersOutWhenAppResignsActive() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.show()
        try requireVisibleWindow(controller.window)

        controller.simulateRevealZoneHover(true)
        XCTAssertTrue(controller.isChromeVisibleForTesting)

        controller.simulateAppResignActiveForTesting()

        XCTAssertFalse(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.toolbarIgnoresMouseEventsForTesting)
        XCTAssertFalse(controller.toolbarIsVisibleForTesting)
    }

    @MainActor
    func testFloatingToolbarOrdersOutWhenMirrorWindowResignsKey() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.show()
        try requireVisibleWindow(controller.window)

        controller.simulateRevealZoneHover(true)
        XCTAssertTrue(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.toolbarIsVisibleForTesting)

        controller.simulateMirrorWindowResignKeyForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.toolbarIgnoresMouseEventsForTesting)
        XCTAssertFalse(controller.toolbarIsVisibleForTesting)
    }

    @MainActor
    func testFloatingToolbarRevealsOnTopZoneHoverAfterMirrorWindowResignsKey() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.show()
        try requireVisibleWindow(controller.window)

        controller.simulateRevealZoneHover(true)
        XCTAssertTrue(controller.isChromeVisibleForTesting)

        controller.simulateMirrorWindowResignKeyForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(controller.isChromeVisibleForTesting)

        controller.simulateRootTopZoneHoverForTesting(true)

        XCTAssertTrue(controller.isChromeVisibleForTesting)
        XCTAssertFalse(controller.toolbarIgnoresMouseEventsForTesting)
        XCTAssertTrue(controller.toolbarIsVisibleForTesting)
    }

    @MainActor
    func testFloatingToolbarRevealsFromDetachedZoneAfterMirrorWindowResignsKey() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.show()
        try requireVisibleWindow(controller.window)

        controller.simulateRevealZoneHover(true)
        XCTAssertTrue(controller.isChromeVisibleForTesting)

        controller.simulateMirrorWindowResignKeyForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(controller.isChromeVisibleForTesting)

        controller.simulateRevealZoneMouseMoveForTesting(true)

        XCTAssertTrue(controller.isChromeVisibleForTesting)
        XCTAssertFalse(controller.toolbarIgnoresMouseEventsForTesting)
        XCTAssertTrue(controller.toolbarIsVisibleForTesting)
    }

    @MainActor
    func testFloatingToolbarAcceptsMouseMovedEventsForInactiveHoverReveal() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)

        let toolbar = try XCTUnwrap(controller.toolbarWindowForTesting)

        XCTAssertTrue(toolbar.acceptsMouseMovedEvents)
    }

    func testFloatingToolbarMouseDownActivatesParentWindowBeforeForwardingClick() throws {
        let source = try String(contentsOfFile: "Sources/PhoneRelay/Mirror/MirrorContentWindowController.swift", encoding: .utf8)

        XCTAssertTrue(source.contains("parentWindowToActivate?.makeKeyAndOrderFront(nil)"))
        XCTAssertTrue(source.contains("NSApp.activate(ignoringOtherApps: true)"))
    }

    func testTopBandMouseDownRevealsChromeInsteadOfForwardingPhoneTap() throws {
        let source = try String(contentsOfFile: "Sources/PhoneRelay/Mirror/MirrorContentWindowController.swift", encoding: .utf8)

        XCTAssertTrue(source.contains("shouldRevealChromeFromPointerEvent(event)"))
        XCTAssertTrue(source.contains("activateMirrorForChromeInteraction()"))
        XCTAssertTrue(source.contains("handleRootHoverChange(true)"))
        XCTAssertTrue(source.contains("return event.normalized.y >= 1 - activationRatio"))
    }

    @MainActor
    func testFloatingToolbarOrdersOutBeforeMirrorMinimizes() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.show()
        try requireVisibleWindow(controller.window)

        controller.simulateRevealZoneHover(true)
        XCTAssertTrue(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.toolbarIsVisibleForTesting)

        controller.simulateWindowWillMiniaturizeForTesting()

        XCTAssertFalse(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.toolbarIgnoresMouseEventsForTesting)
        XCTAssertFalse(controller.toolbarIsVisibleForTesting)
    }

    @MainActor
    func testFloatingToolbarOrdersOutAfterMirrorMiniaturizes() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        controller.show()
        try requireVisibleWindow(controller.window)

        controller.simulateRevealZoneHover(true)
        XCTAssertTrue(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.toolbarIsVisibleForTesting)

        controller.simulateWindowDidMiniaturizeForTesting()

        XCTAssertFalse(controller.isChromeVisibleForTesting)
        XCTAssertTrue(controller.toolbarIgnoresMouseEventsForTesting)
        XCTAssertFalse(controller.toolbarIsVisibleForTesting)
    }

    @MainActor
    func testMirrorDeminiaturizeLeavesToolbarHidden() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)

        controller.simulateWindowDidDeminiaturizeForTesting()

        XCTAssertTrue(controller.toolbarIgnoresMouseEventsForTesting)
        XCTAssertFalse(controller.isChromeVisibleForTesting)
    }

    @MainActor
    func testFloatingToolbarIsASeparateChildWindowAboveTheMirror() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)
        let toolbar = try XCTUnwrap(controller.toolbarWindowForTesting)

        // The toolbar is its own window attached to (not inside) the mirror.
        XCTAssertTrue(window.childWindows?.contains(toolbar) ?? false)
        XCTAssertFalse(controller.renderView.subviews.contains(controller.chromeBarForTesting))
        XCTAssertEqual(toolbar.frame.width, window.frame.width, accuracy: 0.5)
        XCTAssertEqual(toolbar.frame.height, MirrorContentWindowController.toolbarBarHeight, accuracy: 0.5)
    }

    @MainActor
    func testClassicKeepsOldRoundedPhoneShapeInsideChromeShell() throws {
        let key = AppModel.mirrorCornerStyleDefaultsKey
        let original = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(original, forKey: key) }
        let model = AppModel()
        model.mirrorCornerStyle = .classic
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)

        XCTAssertLessThanOrEqual(controller.renderView.cornerRadius, MirrorContentWindowController.maximumMirrorCornerRadius)
        XCTAssertTrue(controller.renderView.layer?.masksToBounds ?? false)
    }

    @MainActor
    func testInnerMirrorRadiusLeavesVisibleAppKitShellPadding() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)

        XCTAssertEqual(
            controller.renderView.cornerRadius,
            controller.shellCornerRadiusForTesting - controller.renderBottomInsetForTesting,
            accuracy: 0.001
        )
    }

    @MainActor
    func testClassicInsetsAndCornerRadiiScaleWithWindowSize() throws {
        let key = AppModel.mirrorCornerStyleDefaultsKey
        let original = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(original, forKey: key) }
        let model = AppModel()
        model.mirrorCornerStyle = .classic
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)

        controller.setStreamSize(width: 1080, height: 2340)

        window.setFrame(NSRect(origin: window.frame.origin, size: window.maxSize), display: true, animate: false)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        window.contentView?.layoutSubtreeIfNeeded()
        let largeBottomInset = controller.renderBottomInsetForTesting
        let largeShellRadius = controller.shellCornerRadiusForTesting
        let largeMirrorRadius = controller.renderView.cornerRadius

        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true, animate: false)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        window.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(controller.renderBottomInsetForTesting, 0)
        XCTAssertEqual(controller.renderView.frame.minY, 0, accuracy: 0.01)
        XCTAssertEqual(controller.renderView.frame.minX, 0, accuracy: 0.01)
        XCTAssertEqual(largeBottomInset, 0)
        XCTAssertLessThan(controller.shellCornerRadiusForTesting, largeShellRadius)
        XCTAssertLessThan(controller.renderView.cornerRadius, largeMirrorRadius)
        XCTAssertEqual(controller.renderView.cornerRadius, MirrorContentWindowController.minimumMirrorCornerRadius, accuracy: 0.01)
        XCTAssertEqual(
            controller.shellCornerRadiusForTesting,
            controller.renderView.cornerRadius + controller.renderBottomInsetForTesting,
            accuracy: 0.001
        )
    }

    @MainActor
    func testMirrorRenderViewReportsMouseMovementForChromeHoverTracking() throws {
        let renderView = MirrorRenderView(frame: NSRect(x: 0, y: 0, width: 390, height: 850))
        var reportedEvent: NSEvent?
        renderView.onMouseMoved = { event in
            reportedEvent = event
        }

        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: NSPoint(x: 120, y: 300),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ))

        renderView.mouseMoved(with: event)

        XCTAssertIdentical(reportedEvent, event)
    }

    @MainActor
    func testFullscreenMirrorSuppressesChromeAndUsesPhoneOnlyInset() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)
        let rootView = try XCTUnwrap(window.contentView)

        controller.setStreamSize(width: 1080, height: 2340)
        controller.setFullscreenChromeSuppressedForTesting(true)

        XCTAssertTrue(controller.isFullscreenChromeSuppressedForTesting)
        XCTAssertEqual(controller.renderTopInsetForTesting, 0, accuracy: 0.001)
        XCTAssertFalse(controller.isChromeVisibleForTesting)
        XCTAssertEqual(
            controller.windowWillResize(window, to: NSSize(width: 1920, height: 1080)),
            NSSize(width: 1920, height: 1080)
        )

        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: NSPoint(x: window.frame.width / 2, y: window.frame.height - 2),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ))
        rootView.mouseMoved(with: event)

        XCTAssertFalse(controller.isChromeVisibleForTesting)
    }

    @MainActor
    func testLeavingFullscreenRestoresTopChromeBandLayout() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)

        controller.setFullscreenChromeSuppressedForTesting(true)
        controller.setFullscreenChromeSuppressedForTesting(false)

        XCTAssertFalse(controller.isFullscreenChromeSuppressedForTesting)
        XCTAssertEqual(
            controller.renderTopInsetForTesting,
            MirrorContentWindowController.visibleChromeRenderTopInset,
            accuracy: 0.001
        )
    }

    @MainActor
    func testLeavingFullscreenRestoresPreviousWindowFrame() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)
        let normalFrame = NSRect(x: 120, y: 140, width: 520, height: 980)
        let fullscreenFrame = NSRect(x: 0, y: 0, width: 1920, height: 1080)

        window.setFrame(normalFrame, display: true, animate: false)
        controller.setFullscreenChromeSuppressedForTesting(true)
        window.setFrame(fullscreenFrame, display: true, animate: false)

        controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window))

        XCTAssertFalse(controller.isFullscreenChromeSuppressedForTesting)
        XCTAssertEqual(window.frame.origin.x, normalFrame.origin.x, accuracy: 0.001)
        XCTAssertEqual(window.frame.origin.y, normalFrame.origin.y, accuracy: 0.001)
        XCTAssertEqual(window.frame.width, normalFrame.width, accuracy: 0.001)
        XCTAssertEqual(window.frame.height, normalFrame.height, accuracy: 0.001)
    }

    @MainActor
    func testFullscreenSizedRestoredWindowUsesPhoneOnlyPresentation() throws {
        let model = AppModel()
        let session = MirrorSession(model: model, serial: nil)
        let controller = MirrorContentWindowController(model: model, session: session)
        let window = try XCTUnwrap(controller.window)
        let screenFrame = try XCTUnwrap(NSScreen.main?.frame)

        window.setFrame(screenFrame, display: true, animate: false)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))

        XCTAssertTrue(controller.isFullscreenChromeSuppressedForTesting)
        XCTAssertEqual(controller.renderTopInsetForTesting, 0, accuracy: 0.001)
        XCTAssertFalse(controller.isChromeVisibleForTesting)
    }

}

private extension NSView {
    var allSubviews: [NSView] {
        subviews + subviews.flatMap(\.allSubviews)
    }

    var allTextFieldValues: [String] {
        allSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set() {
        lock.lock()
        stored = true
        lock.unlock()
    }
}

func waitForFlag(_ flag: LockedFlag, timeout: TimeInterval = 1) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if flag.value {
            return true
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return false
}

private extension MirrorWindowChromeTests {
    static func mediaKeyEvent(keyType: Int, keyState: Int = 0xA) -> NSEvent? {
        NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: (keyType << 16) | (keyState << 8),
            data2: -1
        )
    }
}
