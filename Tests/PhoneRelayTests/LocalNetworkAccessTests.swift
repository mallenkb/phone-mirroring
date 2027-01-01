import Network
import XCTest
@testable import PhoneRelay

/// The Local Network status follows macOS's own answers. It used to come from
/// a one-off check that reported "Not confirmed" after two seconds.
final class LocalNetworkAccessTests: XCTestCase {
    private final class FakeBrowsers: @unchecked Sendable {
        private let lock = NSLock()
        private var current: [String: StubBonjourBrowser] = [:]
        private var launches = 0

        func launch(_ type: String, _ browser: StubBonjourBrowser) {
            lock.withLock { current[type] = browser; launches += 1 }
        }
        var launchCount: Int { lock.withLock { launches } }
        func send(_ state: NWBrowser.State, to type: String) {
            let browser = lock.withLock { current[type] }
            browser?.stateUpdateHandler?(state)
        }
        func send(_ state: NWBrowser.State) {
            for browser in lock.withLock({ Array(current.values) }) { browser.stateUpdateHandler?(state) }
        }
    }

    private static let denied = NWBrowser.State.waiting(.dns(BonjourServiceMonitor.policyDeniedErrorCode))

    private func makeMonitor() -> (BonjourServiceMonitor, FakeBrowsers) {
        let browsers = FakeBrowsers()
        let monitor = BonjourServiceMonitor(
            makeBrowser: { type in StubBonjourBrowser { browsers.launch(type, $0) } },
            enqueueRestart: { _, _ in }
        )
        return (monitor, browsers)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testOnlyMacOSAnswersChangeTheStatus() {
        let (monitor, browsers) = makeMonitor()
        _ = monitor.serviceSnapshot()
        XCTAssertEqual(monitor.localNetworkAccess, .checking)
        // No network yet says nothing about the permission.
        browsers.send(.waiting(.posix(.ENETDOWN)))
        XCTAssertEqual(monitor.localNetworkAccess, .unavailable)
        browsers.send(.ready)
        XCTAssertEqual(monitor.localNetworkAccess, .allowed)
        browsers.send(.waiting(.posix(.ENETDOWN)))
        XCTAssertEqual(monitor.localNetworkAccess, .allowed)
        browsers.send(Self.denied)
        XCTAssertEqual(monitor.localNetworkAccess, .blocked)
        browsers.send(.ready)
        XCTAssertEqual(monitor.localNetworkAccess, .allowed)
    }

    func testRecheckRestartsOnlyARefusedSearch() async {
        let (monitor, browsers) = makeMonitor()
        _ = monitor.serviceSnapshot()
        let types = BonjourServiceMonitor.serviceTypes.count
        XCTAssertEqual(browsers.launchCount, types)

        browsers.send(Self.denied)
        monitor.recheckLocalNetworkAccess()
        await waitUntil { browsers.launchCount == types * 2 }
        XCTAssertEqual(browsers.launchCount, types * 2)
        XCTAssertEqual(monitor.localNetworkAccess, .blocked, "a restart alone is not an answer")

        browsers.send(.ready)
        monitor.recheckLocalNetworkAccess()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(browsers.launchCount, types * 2, "a working search is left alone")
    }

    @MainActor
    func testModelFollowsLateAnswersWithoutATimeout() async {
        let (monitor, browsers) = makeMonitor()
        let model = AppModel(startBackgroundServices: false, pairedPhones: [], localNetworkMonitor: monitor)
        model.recheckLocalNetworkAccess()
        XCTAssertEqual(model.localNetworkAccess, .checking)
        // Longer than the old limit.
        try? await Task.sleep(nanoseconds: 2_200_000_000)
        XCTAssertEqual(model.localNetworkAccess, .checking)
        browsers.send(.ready)
        await waitUntil { model.isLocalNetworkAllowed }
        XCTAssertEqual(model.connectionHealthSnapshot.localNetworkPermission.value, "Allowed")
        browsers.send(Self.denied)
        await waitUntil { model.localNetworkAccess == .blocked }
        XCTAssertEqual(model.connectionHealthSnapshot.localNetworkPermission.value, "Blocked")
    }

    @MainActor
    func testANewModelShowsAnAnswerThatAlreadyArrived() {
        let (monitor, browsers) = makeMonitor()
        _ = monitor.serviceSnapshot()
        browsers.send(.ready)
        let model = AppModel(startBackgroundServices: false, pairedPhones: [], localNetworkMonitor: monitor)
        XCTAssertTrue(model.isLocalNetworkAllowed)
    }

    func testDifferentServiceCannotClearPolicyDenial() {
        let (monitor, browsers) = makeMonitor()
        _ = monitor.serviceSnapshot()
        let types = BonjourServiceMonitor.serviceTypes
        browsers.send(Self.denied, to: types[0])
        browsers.send(.ready, to: types[1])
        XCTAssertEqual(monitor.localNetworkAccess, .blocked)
        browsers.send(.ready, to: types[0])
        XCTAssertEqual(monitor.localNetworkAccess, .allowed)
    }

    @MainActor
    func testADBDeviceCannotHideBlockedDiscoveryAndRecoveryClearsHint() async {
        let (monitor, browsers) = makeMonitor()
        _ = monitor.serviceSnapshot()
        browsers.send(Self.denied)
        let model = AppModel(startBackgroundServices: false, pairedPhones: [], localNetworkMonitor: monitor)
        model.latestAuthorizedADBDevices = [.init(serial: "emulator-5554", product: "fixture", model: "Test", isUSB: false)]
        XCTAssertEqual(model.localNetworkAccess, .blocked)
        XCTAssertTrue(model.presentLocalNetworkPermissionHint())
        browsers.send(.ready)
        await waitUntil { model.isLocalNetworkAllowed }
        XCTAssertNil(model.activeError)
        XCTAssertNil(model.lastConnectionStall)
        XCTAssertFalse(model.presentLocalNetworkPermissionHint())
    }

    func testOnlyBlockedLooksLikeAProblem() {
        XCTAssertEqual(AppModel.localNetworkHealthItem(.checking).level, .neutral)
        XCTAssertEqual(AppModel.localNetworkHealthItem(.unavailable).level, .neutral)
        XCTAssertEqual(AppModel.localNetworkHealthItem(.allowed).level, .ok)
        XCTAssertEqual(AppModel.localNetworkHealthItem(.blocked).level, .issue)
    }

    @MainActor
    private func noRouteOutcome(
        answer: NWBrowser.State, portAnswers: Bool
    ) async throws -> AppModel.AutomaticWirelessAttemptOutcome {
        let fake = try FakeADB(script: """
        #!/bin/sh
        case "$1" in connect) echo "failed to connect to '$2': No route to host" ;; esac
        """)
        defer { fake.cleanup() }
        let probe = AppModel.adbTCPPortProbe
        AppModel.adbTCPPortProbe = { _ in portAnswers }
        defer { AppModel.adbTCPPortProbe = probe }
        let isolated = IsolatedPairedPhoneStore()
        defer { isolated.cleanup() }
        let key = AppModel.legacyWirelessCompatibilityDefaultsKey
        let legacySetting = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(legacySetting, forKey: key) }

        let record = PairedPhoneRecord(
            id: "SERIAL1", displayName: "Test phone", lastAddress: "127.0.0.1:38505",
            usbSerial: "SERIAL1", wifiAddress: "127.0.0.1:38505",
            firstPaired: Date(), lastConnected: Date()
        )
        let (monitor, browsers) = makeMonitor()
        _ = monitor.serviceSnapshot()
        browsers.send(answer)
        let model = AppModel(
            startBackgroundServices: false, pairedPhones: [record],
            store: isolated.store, localNetworkMonitor: monitor
        )
        model.legacyWirelessCompatibilityEnabled = false   // skips the sweep of the real network
        let task = model.connectionCoordinator.beginAutomaticReconnectTask()
        let attempt = try XCTUnwrap(model.connectionCoordinator.beginAutomaticReconnect(recordID: record.id))
        let outcome = await model.performAutomaticWirelessReconnect(
            record: record, taskGeneration: task, attemptGeneration: attempt
        )
        await model.connectionCoordinator.adbDaemonRecoveryTask?.value
        return outcome
    }

    @MainActor
    func testNoRouteBlamesMacOSOnlyWithEvidenceOfABlock() async throws {
        typealias Failure = ConnectionCoordinator.AutomaticReconnectFailure
        let cases: [(NWBrowser.State, Bool, Failure)] = [
            (.ready, false, .temporarilyUnavailable),
            (.ready, true, .temporarilyUnavailable),
            (.setup, false, .temporarilyUnavailable),
            (.waiting(.posix(.ENETDOWN)), false, .temporarilyUnavailable),
            (Self.denied, false, .localNetworkDenied)
        ]
        for (answer, portAnswers, expected) in cases {
            let outcome = try await noRouteOutcome(answer: answer, portAnswers: portAnswers)
            guard case .failed(let failure) = outcome else { return XCTFail("expected a failure") }
            XCTAssertEqual(failure, expected)
        }
    }
}
