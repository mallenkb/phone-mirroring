import XCTest
@testable import PhoneRelay

/// A physical power press must never synthesize an additional wake key.
final class PhoneWakeInputTests: XCTestCase {
    private final class Inputs: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [PhoneWakeInputMonitor.Input] = []
        func add(_ value: PhoneWakeInputMonitor.Input) { lock.withLock { values.append(value) } }
        var all: [PhoneWakeInputMonitor.Input] { lock.withLock { values } }
    }

    private static let displayOn = ScrcpyControlChannel.displayPowerMessage(.normal)
    private static let displayOff = ScrcpyControlChannel.displayPowerMessage(.off)

    private func wait(_ seconds: TimeInterval = 5, until condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func lineCount(_ url: URL, containing text: String) -> Int {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            .split(separator: "\n").filter { $0.contains(text) }.count
    }

    func testOnlyTheTwoFixedTokensAreAccepted() {
        XCTAssertEqual(PhoneWakeInputMonitor.Input(rawValue: "touch"), .touch)
        XCTAssertEqual(PhoneWakeInputMonitor.Input(rawValue: "powerButton"), .powerButton)
        XCTAssertNil(PhoneWakeInputMonitor.Input(rawValue: "EV_KEY BTN_TOUCH DOWN"))
        XCTAssertNil(PhoneWakeInputMonitor.Input(rawValue: "touch extra"))
    }

    func testPhoneFiltersEventsBeforeADBIncludingOnSharedInputNodes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneRelayTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let getevent = directory.appendingPathComponent("getevent")
        try """
        #!/bin/sh
        if [ "$1" != "-pl" ]; then
          echo "EV_ABS ABS_MT_POSITION_X 000004d2"
          echo "EV_KEY KEY_POWER UP"
          echo "EV_KEY KEY_VOLUMEDOWN DOWN"
          case "$2" in
            */event8) echo "EV_KEY BTN_TOUCH DOWN";;
            */event2) echo "EV_KEY BTN_TOUCH DOWN"; echo "EV_KEY KEY_POWER DOWN";;
            *) echo "EV_KEY KEY_POWER DOWN";;
          esac
          exit
        fi
        cat <<'END'
        add device 1: /dev/input/event8
          name:     "sec_touchscreen"
            KEY (0001): KEY_SLEEP             KEY_WAKEUP            0118
                        BTN_TOOL_FINGER       BTN_TOUCH             BTN_GRIPL2
        add device 2: /dev/input/event5
          name:     "range_sensor"
        add device 3: /dev/input/event2
          name:     "pmic_pwrkey"
            KEY (0001): KEY_POWER BTN_TOUCH
        add device 4: /dev/input/event0
          name:     "gpio-keys"
        END
        """.write(to: getevent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: getevent.path)

        // Android's shell is a ksh, so check that as well as sh.
        for shell in ["/bin/sh", "/bin/ksh"] {
            for includeTouch in [true, false] {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: shell)
                process.arguments = ["-c", PhoneWakeInputMonitor.phoneCommand(includeTouch: includeTouch)]
                process.environment = ["PATH": "\(directory.path):/usr/bin:/bin"]
                process.standardOutput = output
                try process.run()
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0)
                let tokens = text.split(whereSeparator: \.isNewline).map(String.init).sorted()
                XCTAssertEqual(tokens, includeTouch ? ["powerButton", "touch", "touch"] : ["powerButton"], shell)
            }
        }
    }

    func testReportsTheFirstInputOnceAndThenStops() async throws {
        let fake = try FakeADB(script: """
        #!/bin/sh
        printf 'ignored\\r\\ntou'
        sleep 0.2
        printf 'ch\\r\\npowerButton\\r\\n'
        exec sleep 30
        """)
        defer { fake.cleanup() }
        let inputs = Inputs()
        let monitor = PhoneWakeInputMonitor(serial: nil) { inputs.add($0) }
        monitor.start()
        await wait { !inputs.all.isEmpty }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(inputs.all, [.touch])
    }

    func testMonitorRecoversAfterMoreThanThreeQuickFailures() async throws {
        let fake = try FakeADB(script: """
        #!/bin/sh
        echo run >> "$ADB_FAKE_LOG"
        if [ "$(grep -c run "$ADB_FAKE_LOG")" -ge 4 ]; then echo touch; exec sleep 30; fi
        """)
        defer { fake.cleanup() }
        let inputs = Inputs()
        let monitor = PhoneWakeInputMonitor(serial: nil, retryDelay: 0.02) { inputs.add($0) }
        defer { monitor.stop() }
        monitor.start()
        await wait { !inputs.all.isEmpty }
        XCTAssertEqual(inputs.all, [.touch])
        XCTAssertEqual(lineCount(fake.log, containing: "run"), 4)
    }

    @MainActor
    private func withSession(
        event: String, includeTouch: Bool = true,
        _ body: @MainActor (MirrorSession, FakeControlSocket, FakeADB) async throws -> Void
    ) async throws {
        let key = "MirrorBehavior.clipboardSyncEnabled"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let touchKey = "MirrorBehavior.tapPhoneToWake"
        let previous = UserDefaults.standard.object(forKey: touchKey)
        defer { UserDefaults.standard.set(previous, forKey: touchKey) }
        let fake = try FakeADB(script: """
        #!/bin/sh
        case "$*" in
          *getevent*) echo listen >> "$ADB_FAKE_LOG"; sleep 0.2; echo "\(event)"; exec sleep 30 ;;
          *dumpsys*) echo state >> "$ADB_FAKE_LOG"; echo interactiveState=INTERACTIVE_STATE_SLEEP ;;
        esac
        """)
        defer { fake.cleanup() }
        let isolated = IsolatedPairedPhoneStore()
        defer { isolated.cleanup() }
        let model = AppModel(startBackgroundServices: false, pairedPhones: [], store: isolated.store)
        model.clipboardSyncEnabled = false
        model.tapPhoneToWake = includeTouch
        let phone = try await FakeControlSocket.start()
        defer { phone.stop() }
        let session = MirrorSession(model: model, serial: nil)
        session.watchesPhoneWakeInput = true
        session.attachControl(channel: phone.channel)
        try await body(session, phone, fake)
        session.stop(reason: "test finished")
    }

    @MainActor
    func testATouchTurnsTheDisplayOnWithoutAWakeKey() async throws {
        try await withSession(event: "touch") { session, phone, _ in
            session.turnDeviceScreenOff(reason: "idle 30s")
            await wait { !session.isDeviceScreenDark }
            XCTAssertFalse(session.isDeviceScreenDark)
            XCTAssertTrue(session.isIdleTimerWaitingForMirrorUse)
            let expected = Self.displayOff + Self.displayOn
            let received = try await phone.bytes(count: expected.count)
            XCTAssertEqual(received, expected)
        }
    }

    @MainActor
    func testPowerPressReleasesDisplayWithoutOverridingSleep() async throws {
        try await withSession(event: "powerButton", includeTouch: false) { session, phone, fake in
            session.turnDeviceScreenOff(reason: "idle 30s")
            let expected = Self.displayOff + Self.displayOn
            let received = try await phone.bytes(count: expected.count)
            XCTAssertEqual(received, expected)
            XCTAssertTrue(session.isIdleTimerWaitingForMirrorUse)
            XCTAssertEqual(lineCount(fake.log, containing: "state"), 0)
        }
    }

    @MainActor
    func testDisabledTapCannotTurnOnDisplay() async throws {
        try await withSession(event: "touch", includeTouch: false) { session, phone, _ in
            session.turnDeviceScreenOff()
            session.phoneWasUsed(.touch)
            try await Task.sleep(nanoseconds: 400_000_000)
            let received = try await phone.bytes(count: Self.displayOff.count)
            XCTAssertEqual(received, Self.displayOff)
            XCTAssertTrue(session.isDeviceScreenDark)
        }
    }

    @MainActor
    func testListensOnlyWhileTheDisplayIsOff() async throws {
        try await withSession(event: "nothing") { session, _, fake in
            session.phoneWasUsed(.touch)
            XCTAssertEqual(lineCount(fake.log, containing: "listen"), 0)
            XCTAssertFalse(session.isIdleTimerWaitingForMirrorUse)
            session.toggleDeviceScreenPower()
            await wait { lineCount(fake.log, containing: "listen") == 1 }
            XCTAssertEqual(lineCount(fake.log, containing: "listen"), 1)
            session.toggleDeviceScreenPower()
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(lineCount(fake.log, containing: "listen"), 1)
        }
    }
}
