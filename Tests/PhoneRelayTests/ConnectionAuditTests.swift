import Network
import XCTest
@testable import PhoneRelay

// Drive callbacks directly without creating or cancelling an unstarted NWBrowser.
final class StubBonjourBrowser: BonjourBrowsing, @unchecked Sendable {
    var stateUpdateHandler: (@Sendable (NWBrowser.State) -> Void)?
    var browseResultsChangedHandler: (@Sendable (Set<NWBrowser.Result>, Set<NWBrowser.Result.Change>) -> Void)?
    private var onStart: ((StubBonjourBrowser) -> Void)?
    private(set) var cancelled = false

    init(onStart: @escaping (StubBonjourBrowser) -> Void) { self.onStart = onStart }
    func start(queue: DispatchQueue) {
        let callback = onStart
        onStart = nil
        callback?(self)
    }
    func cancel() { cancelled = true }
}

final class ConnectionAuditTests: XCTestCase {
    func testSameModelPhonesSurviveAddressSwap() {
        let store = PairedPhoneStore()
        var phones: [PairedPhoneRecord] = []
        for (serial, host) in [("ALPHA", 1), ("BRAVO", 2), ("ALPHA", 2), ("BRAVO", 1)] {
            phones = store.touch(phones, id: serial, displayName: "Pixel 8",
                                 address: "192.0.2.\(host):5555", usbSerial: serial)
        }
        XCTAssertEqual(phones.count, 2)
        XCTAssertEqual(phones.first { $0.resolvedUSBSerial == "ALPHA" }?.resolvedWiFiAddress, "192.0.2.2:5555")
        XCTAssertEqual(phones.first { $0.resolvedUSBSerial == "BRAVO" }?.resolvedWiFiAddress, "192.0.2.1:5555")
    }

    #if DEBUG
    /// Expose only the test script as adb. No device or network access.
    @MainActor
    private func withADB(_ script: String, run: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("adb")
        try ("#!/bin/sh\ncd \"$(dirname \"$0\")\" || exit 1\n" + script)
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let previous = getenv("ANDROID_MIRROR_ADB_PATH").map { String(cString: $0) }
        defer {
            if let previous { setenv("ANDROID_MIRROR_ADB_PATH", previous, 1) }
            else { unsetenv("ANDROID_MIRROR_ADB_PATH") }
        }
        setenv("ANDROID_MIRROR_ADB_PATH", executable.path, 1)
        guard Tooling.toolPath(named: "adb") == executable.path else { return XCTFail("Fixture missing") }
        try await run(directory)
    }

    @MainActor
    func testUSBRepairRequiresMatchingSerial() async throws {
        try await withADB("""
        case "$*" in
          "-s 192.0.2.1:5555 shell getprop ro.serialno") echo ALPHA ;;
          "-s 192.0.2.2:5555 shell getprop ro.serialno") echo BRAVO ;;
          "-s 192.0.2.3:5555 shell getprop ro.serialno") echo unknown ;;
          *) exit 1 ;;
        esac
        """) { _ in
            for host in 1...4 {
                let address = "192.0.2.\(host):5555"
                let approved = await AppModel.verifiedUSBRecoveryAddress(
                    address, expectedSerial: "ALPHA", adb: ADBController()
                )
                XCTAssertEqual(approved, host == 1 ? address : nil)
            }
        }
    }

    @MainActor
    func testDisconnectDuringUSBReadinessCannotOverrideWirelessPairing() async throws {
        try await withADB("""
        case "$*" in
          "start-server") exit 0 ;;
          "pair 192.0.2.12:37123 123456")
            touch pairing
            while [ ! -e cancel ]; do sleep 0.01; done
            exit 1 ;;
          "devices -l") echo 'List of devices attached'; echo 'ALPHA device usb:1 product:a model:Pixel device:a transport_id:1' ;;
          "-s ALPHA shell echo phone-relay-usb-ok")
            touch waiting
            while [ ! -e resume ]; do sleep 0.01; done
            echo phone-relay-usb-ok ;;
          *) echo "$*" >> unexpected; exit 1 ;;
        esac
        """) { directory in
            let suite = "PhoneRelayTests.connection.\(UUID().uuidString)"
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let store = PairedPhoneStore(primaryDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)), suiteNames: [])
            let model = AppModel(startBackgroundServices: false, pairedPhones: [], store: store)
            model.connectViaUSB()
            let pending = try XCTUnwrap(model.connectionCoordinator.usbConnectTask)
            let waiting = directory.appendingPathComponent("waiting").path
            for _ in 0..<150 where !FileManager.default.fileExists(atPath: waiting) {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: waiting))
            model.stopMirroring(suspendAutoConnect: false)
            XCTAssertFalse(model.isPairing)
            XCTAssertNil(model.connectionCoordinator.usbConnectTask)
            model.manualADBTarget = "192.0.2.12:37123"
            model.manualWirelessPairingCode = "123456"
            model.pairManualWirelessTarget()
            let pairing = try XCTUnwrap(model.connectionCoordinator.reconnectTask)
            try Data().write(to: directory.appendingPathComponent("resume"))
            await pending.value
            let paired = directory.appendingPathComponent("pairing").path
            for _ in 0..<150 where !FileManager.default.fileExists(atPath: paired) {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: paired))
            XCTAssertTrue(model.isPairing)
            XCTAssertTrue(model.isManualWirelessPairing)
            XCTAssertFalse(model.isMirroring)
            XCTAssertNil(model.mirrorLaunchTask)
            XCTAssertNil(model.mirrorSession)
            model.stopMirroring(suspendAutoConnect: false)
            try Data().write(to: directory.appendingPathComponent("cancel"))
            await pairing.value
            XCTAssertFalse(model.isPairing)
            XCTAssertFalse(model.isManualWirelessPairing)
            XCTAssertNil(model.connectionCoordinator.reconnectTask)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("unexpected").path))
        }
    }
    #endif

    @MainActor
    func testDiscoveryReleasesOwnerWhilePolling() async {
        var service: DiscoveryService? = DiscoveryService(pollPhones: { [] })
        weak var reference = service
        let updated = expectation(description: "Initial discovery poll")
        service?.start { _ in updated.fulfill() }
        await fulfillment(of: [updated], timeout: 2)
        service = nil
        XCTAssertNil(reference)
    }

    func testFailedBrowserRestartsAndRejectsLateResults() throws {
        var browsers: [String: StubBonjourBrowser] = [:]
        var restart: (@Sendable () -> Void)?
        let monitor = BonjourServiceMonitor(
            makeBrowser: { type in StubBonjourBrowser { browsers[type] = $0 } },
            enqueueRestart: { _, work in restart = work }
        )
        let type = "_adb._tcp"
        _ = monitor.serviceSnapshot()
        for browser in browsers.values { browser.stateUpdateHandler?(.ready) }
        let old = try XCTUnwrap(browsers[type])
        monitor.apply(names: ["removed"], forType: type, browser: old)
        XCTAssertEqual(monitor.currentServices()?.map(\.instance), ["removed"])
        let state = try XCTUnwrap(old.stateUpdateHandler)
        state(.failed(.posix(.ENETDOWN)))
        XCTAssertNil(monitor.currentServices())
        try XCTUnwrap(restart)()
        let replacement = try XCTUnwrap(browsers[type])
        XCTAssertTrue(old.cancelled)
        XCTAssertFalse(old === replacement)
        replacement.stateUpdateHandler?(.ready)
        XCTAssertEqual(monitor.currentServices()?.count, 0)
        monitor.apply(names: ["current"], forType: type, browser: replacement)
        monitor.apply(names: ["stale"], forType: type, browser: old)
        state(.cancelled)
        XCTAssertEqual(monitor.currentServices()?.map(\.instance), ["current"])
    }
}
