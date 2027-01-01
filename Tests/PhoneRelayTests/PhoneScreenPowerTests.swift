import AppKit
import XCTest
@testable import PhoneRelay

/// ⌘L turns the phone's display off and back on. From 1.0.9 to 1.0.48 every
/// press sent "off", so the display could not be turned back on from the Mac.
final class PhoneScreenPowerTests: XCTestCase {
    private static let off = ScrcpyControlChannel.displayPowerMessage(.off)
    /// The display comes on before the wake key. The other way round, the
    /// server would turn it off again.
    private static let on = ScrcpyControlChannel.displayPowerMessage(.normal)
        + ScrcpyControlChannel.keycodeMessage(action: .down, key: .wakeUp)
        + ScrcpyControlChannel.keycodeMessage(action: .up, key: .wakeUp)

    @MainActor
    private func withSession(
        _ body: @MainActor (AppModel, MirrorSession, FakeControlSocket) async throws -> Void
    ) async throws {
        let key = "MirrorBehavior.clipboardSyncEnabled"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let isolated = IsolatedPairedPhoneStore()
        defer { isolated.cleanup() }
        let model = AppModel(startBackgroundServices: false, pairedPhones: [], store: isolated.store)
        model.clipboardSyncEnabled = false   // keeps the Mac's clipboard out of the test
        let phone = try await FakeControlSocket.start()
        defer { phone.stop() }
        let session = MirrorSession(model: model, serial: nil)
        session.attachControl(channel: phone.channel)
        try await body(model, session, phone)
    }

    @MainActor
    func testRepeatedScreenShortcutIsConsumedWithoutTogglingAgain() async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "l", charactersIgnoringModifiers: "l",
            isARepeat: true, keyCode: 37
        ))
        XCTAssertTrue(MirrorSession.isMirrorCommandShortcut(event))
        XCTAssertTrue(AppModel.shouldConsumeForwardedKeyEvent(event))
        try await withSession { _, session, _ in
            session.forwardKeyEvent(event)
            XCTAssertFalse(session.isDeviceScreenDark)
        }
    }

    func testWireFormat() {
        XCTAssertEqual([UInt8](ScrcpyControlChannel.displayPowerMessage(.normal)), [10, 2])
        XCTAssertEqual(ScrcpyControlChannel.AndroidKey.wakeUp.rawValue, 224)
    }

    @MainActor
    func testEachPressSwitchesTheDisplay() async throws {
        try await withSession { _, session, phone in
            session.toggleDeviceScreenPower()
            XCTAssertTrue(session.isDeviceScreenDark)
            session.toggleDeviceScreenPower()
            XCTAssertFalse(session.isDeviceScreenDark)
            session.toggleDeviceScreenPower()
            let expected = Self.off + Self.on + Self.off
            let received = try await phone.bytes(count: expected.count)
            XCTAssertEqual(received, expected)
        }
    }

    @MainActor
    func testFirstPressTurnsOnADisplayTheIdleTimerTurnedOff() async throws {
        try await withSession { _, session, phone in
            session.turnDeviceScreenOff(reason: "idle 30s")
            session.toggleDeviceScreenPower()
            let expected = Self.off + Self.on
            let received = try await phone.bytes(count: expected.count)
            XCTAssertEqual(received, expected)
        }
    }

    @MainActor
    func testPressWithNoConnectionDoesNotClaimTheDisplayIsOff() {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        let session = MirrorSession(model: model, serial: nil)
        session.toggleDeviceScreenPower()
        XCTAssertFalse(session.isDeviceScreenDark)
        XCTAssertEqual(model.phoneScreenMenuTitle, "Turn Phone Screen Off")
    }

    func testFailedWriteRestoresOnlyTheMostRecentCommand() {
        var power = PhoneScreenPower()
        let original = power
        power.didTurnDisplayOff()
        power.restoreAfterFailedWrite(original)
        XCTAssertFalse(power.isDark)
        power.didTurnDisplayOff()
        power.restoreAfterFailedWrite(original)
        XCTAssertTrue(power.isDark)
    }

    func testAnAwakeAnswerDoesNotHideThatTheDisplayIsOff() {
        var power = PhoneScreenPower()
        power.didTurnDisplayOff()
        // Android reports "awake" while only the display is off.
        power.observe(isAsleep: false, asOf: power.commandCount)
        XCTAssertTrue(power.isDark)
    }

    func testThePhonesOwnPowerButtonEndsTheDisplayOffState() {
        var power = PhoneScreenPower()
        power.didTurnDisplayOff()
        power.observe(isAsleep: true, asOf: power.commandCount)
        XCTAssertTrue(power.isDark)
        power.observe(isAsleep: false, asOf: power.commandCount)
        XCTAssertFalse(power.isDark, "waking the phone turned its display on")
    }

    func testAnAnswerFromBeforeTheLastPressIsIgnored() {
        var power = PhoneScreenPower()
        let askedAt = power.commandCount
        power.didTurnDisplayOff()
        power.observe(isAsleep: true, asOf: askedAt)
        XCTAssertTrue(power.isDisplayOff)
        XCTAssertFalse(power.isAsleep)
    }

    func testReadsWhetherAndroidIsAsleep() {
        let parse = AndroidDeviceLockStateProbe.parseIsAsleep
        XCTAssertEqual(parse("  interactiveState=INTERACTIVE_STATE_SLEEP"), true)
        XCTAssertEqual(parse("  interactiveState=INTERACTIVE_STATE_GOING_TO_SLEEP"), true)
        XCTAssertEqual(parse("  interactiveState=INTERACTIVE_STATE_AWAKE"), false)
        XCTAssertEqual(parse("  interactiveState=INTERACTIVE_STATE_WAKING"), false)
        XCTAssertNil(parse("error: device offline"))
    }
}
