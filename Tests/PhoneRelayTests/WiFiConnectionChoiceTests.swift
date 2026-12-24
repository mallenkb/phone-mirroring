import AppKit
import XCTest
@testable import PhoneRelay

/// The app connects to the phone it meant to, prefers an encrypted connection,
/// and falls back to port 5555. A fake `adb` stands in for the phones.
@MainActor
final class WiFiConnectionChoiceTests: XCTestCase {
    private let ultra = "R5GL84S76GE"
    private let plus = "RFCT10ZLTAJ"
    private var directory: URL!
    private var suite = ""
    private var originalProbe: (@Sendable (String) async -> Bool)!

    override func setUp() async throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhoneRelayTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Each phone is a folder named after an address, holding what it answers.
        let script = """
        #!/bin/sh
        D="\(directory.path)"
        echo "$@" >> "$D/calls"
        if [ "$1" = "connect" ]; then
          if [ -d "$D/$2" ]; then echo "connected to $2"; else echo "failed to connect to '$2': Connection refused"; fi
          exit 0
        fi
        if [ "$1" = "mdns" ]; then cat "$D/mdns" 2>/dev/null; exit 0; fi
        if [ "$1" != "-s" ]; then exit 0; fi
        P="$D/$2"
        [ -d "$P" ] || { echo "error: device '$2' not found"; exit 1; }
        if [ "$3" = "tcpip" ]; then
          mkdir -p "$D/$(cat "$P/ip"):5555"; cp "$P"/* "$D/$(cat "$P/ip"):5555/"; echo "restarting in TCP mode port: 5555"; exit 0
        fi
        case "$4" in CLASSPATH=*) sleep 3; exit 0 ;; esac
        case "$5" in
          ro.*) cat "$P/$5" 2>/dev/null ;;
          route) echo "192.168.68.0/24 dev wlan0 proto kernel scope link src $(cat "$P/ip")" ;;
          */address) cat "$P/mac" 2>/dev/null ;;
          *) [ "$4" = "echo" ] && echo "$5" ;;
        esac
        exit 0
        """
        let adb = directory.appendingPathComponent("adb")
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        setenv("ANDROID_MIRROR_ADB_PATH", adb.path, 1)
        originalProbe = AppModel.adbTCPPortProbe
        let root = directory!
        AppModel.adbTCPPortProbe = { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
        ADBController.bonjourSnapshot = { .unavailable }
        suite = "PhoneRelayTests.choice.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        AppModel.adbTCPPortProbe = originalProbe
        ADBController.bonjourSnapshot = { BonjourServiceMonitor.shared.serviceSnapshot() }
        unsetenv("ANDROID_MIRROR_ADB_PATH")
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Fixtures

    private func phone(
        at address: String, serial: String?, model: String = "SM-S948B",
        mac: String = "8a:6d:ed:00:00:01", bootSerial: String? = nil, sdk: String = "33"
    ) throws {
        let folder = directory.appendingPathComponent(address)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let values = [
            "ro.serialno": serial, "ro.boot.serialno": bootSerial, "ro.product.model": model,
            "ro.build.version.sdk": sdk, "mac": mac, "ip": AppModel.host(in: address)
        ]
        for (name, value) in values {
            try value?.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    private func saved(
        _ serial: String?, id: String? = nil, name: String = "SM-S948B",
        address: String?, mac: String? = nil
    ) -> PairedPhoneRecord {
        PairedPhoneRecord(
            id: id ?? serial ?? address ?? "phone", displayName: name,
            lastAddress: address ?? serial ?? "", usbSerial: serial,
            wifiAddress: address, wifiMACAddress: mac,
            firstPaired: Date(timeIntervalSince1970: 0), lastConnected: Date(timeIntervalSince1970: 0)
        )
    }

    private func model(_ records: [PairedPhoneRecord]) -> AppModel {
        let model = AppModel(
            startBackgroundServices: false, pairedPhones: records,
            store: PairedPhoneStore(primaryDefaults: UserDefaults(suiteName: suite)!, suiteNames: [])
        )
        model.legacyWirelessCompatibilityEnabled = true
        return model
    }

    private func announced(_ serial: String, _ address: String, encrypted: Bool) -> DiscoveredPhone {
        DiscoveredPhone(
            id: encrypted ? "adb-\(serial)-defqta" : "adb-\(serial)", address: address,
            kind: encrypted ? .wirelessDebugging : .legacyTCPIP, lastSeen: Date()
        )
    }

    private var calls: [String] {
        ((try? String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// Runs one automatic attempt and says where it would mirror.
    private func reconnect(_ model: AppModel, _ record: PairedPhoneRecord) async -> String? {
        let task = model.connectionCoordinator.beginAutomaticReconnectTask()
        let attempt = model.connectionCoordinator.beginAutomaticReconnect(recordID: record.id)!
        // The subnet sweep would search the real network.
        model.connectionCoordinator.wifiAddressRecoveryAttemptedAt[record.id] = Date()
        let outcome = await model.performAutomaticWirelessReconnect(
            record: record, taskGeneration: task, attemptGeneration: attempt
        )
        guard case .connected(let address, _) = outcome else { return nil }
        return address
    }

    // MARK: - Right phone

    func testAnotherPhoneAtTheSavedAddressIsRejectedAndNothingIsOverwritten() async throws {
        try phone(at: "192.168.68.58:5555", serial: plus, model: "SM-S906B")
        let record = saved(ultra, id: "192.168.68.58:5555", address: "192.168.68.58:5555")
        let model = model([record])

        let address = await reconnect(model, record)

        XCTAssertNil(address)
        XCTAssertEqual(model.pairedPhones.count, 1)
        XCTAssertEqual(model.pairedPhones[0].resolvedUSBSerial, ultra)
        XCTAssertEqual(model.pairedPhones[0].displayName, "SM-S948B")
        XCTAssertNil(model.pairedPhones[0].resolvedWiFiAddress)
        XCTAssertTrue(calls.contains("disconnect 192.168.68.58:5555"))
    }

    func testTheOnlyPhoneInSightDoesNotStandInForAKnownOne() {
        let record = saved(ultra, address: "192.168.68.58:5555")
        XCTAssertNil(AppModel.rememberedConnectablePhone(
            for: record, in: [announced(plus, "192.168.68.61:5555", encrypted: false)],
            allowSingleCandidateFallback: true
        ))
    }

    func testAPhoneThatMovedIsFoundBesideAWrongOne() async throws {
        try phone(at: "192.168.68.58:5555", serial: plus)
        try phone(at: "192.168.68.70:5555", serial: ultra)
        let record = saved(ultra, address: "192.168.68.58:5555")
        let model = model([record, saved(plus, address: "192.168.68.61:5555")])
        model.setDiscoveredPhonesForTesting([
            announced(plus, "192.168.68.58:5555", encrypted: false),
            announced(ultra, "192.168.68.70:5555", encrypted: false)
        ])
        let address = await reconnect(model, record)
        XCTAssertEqual(address, "192.168.68.70:5555")
    }

    func testIdentityUsesTheBestProofThePhoneOffers() async throws {
        let adb = ADBController()
        let expected = AppModel.expectedPhone(
            for: saved("RZGLA17V12V", name: "SM-S906B", address: nil, mac: "12:f7:73:00:00:09"),
            among: [saved(ultra, address: nil)]
        )
        // Out-of-date serial, same Wi-Fi hardware address and model.
        try phone(at: "10.0.0.1:5555", serial: plus, model: "SM-S906B", mac: "12:f7:73:00:00:09")
        var identity = await AppModel.identifyPhone(at: "10.0.0.1:5555", expected: expected, adb: adb)
        XCTAssertEqual(identity, .same(serial: plus))
        // Same model, different hardware.
        try phone(at: "10.0.0.2:5555", serial: "RZZZZZZZZZ1", model: "SM-S906B")
        identity = await AppModel.identifyPhone(at: "10.0.0.2:5555", expected: expected, adb: adb)
        XCTAssertEqual(identity, .other(serial: "RZZZZZZZZZ1"))
        // The serial shown over USB can be the boot serial.
        try phone(at: "10.0.0.3:5555", serial: "0123456789", bootSerial: "RZGLA17V12V")
        identity = await AppModel.identifyPhone(at: "10.0.0.3:5555", expected: expected, adb: adb)
        XCTAssertEqual(identity, .same(serial: "0123456789"))
        // No serial at all: only an unshared model counts.
        try phone(at: "10.0.0.4:5555", serial: nil, model: "SM-S906B")
        identity = await AppModel.identifyPhone(at: "10.0.0.4:5555", expected: expected, adb: adb)
        XCTAssertEqual(identity, .same(serial: nil))
        try phone(at: "10.0.0.5:5555", serial: nil, model: "Pixel 9")
        identity = await AppModel.identifyPhone(at: "10.0.0.5:5555", expected: expected, adb: adb)
        XCTAssertEqual(identity, .other(serial: nil))
        // Gone before it could be asked.
        identity = await AppModel.identifyPhone(at: "10.0.0.6:5555", expected: expected, adb: adb)
        XCTAssertEqual(identity, .unreadable)
    }

    func testAnOldSerialIsCorrectedAndThePhoneStaysOneEntry() async throws {
        try phone(at: "Android-3.local:5555", serial: plus, model: "SM-S906B", mac: "12:f7:73:00:00:09")
        let record = saved(
            "RZGLA17V12V", id: "Android-3.local:5555", name: "SM-S906B",
            address: "Android-3.local:5555", mac: "12:f7:73:00:00:09"
        )
        let model = model([record, saved(ultra, address: "192.168.68.58:5555")])
        let address = await reconnect(model, record)
        XCTAssertEqual(address, "Android-3.local:5555")
        XCTAssertEqual(model.pairedPhones.count, 2)
        XCTAssertEqual(model.pairedPhones[0].resolvedUSBSerial, plus)
    }

    func testSavingAPhoneTakesItsAddressBackFromAnotherEntry() {
        let model = model([saved(ultra, id: "192.168.68.58:5555", address: "192.168.68.58:5555")])
        model.touchPairedPhone(
            id: "192.168.68.58:5555", displayName: "SM-S906B", address: "192.168.68.58:5555",
            usbSerial: plus, wifiAddress: "192.168.68.58:5555"
        )
        XCTAssertEqual(model.pairedPhones.count, 2)
        let first = model.pairedPhones.first { $0.resolvedUSBSerial == ultra }
        let second = model.pairedPhones.first { $0.resolvedUSBSerial == plus }
        XCTAssertNil(first?.resolvedWiFiAddress)
        XCTAssertEqual(second?.id, plus)
        XCTAssertEqual(second?.resolvedWiFiAddress, "192.168.68.58:5555")
    }

    func testACableReadingMergesAnEntrySavedWithAnOldSerial() {
        let model = model([saved(
            "RZGLA17V12V", id: "Android-3.local:5555", name: "SM S906B",
            address: "Android-3.local:5555", mac: "12:f7:73:00:00:09"
        )])
        model.touchPairedPhone(
            id: plus, displayName: "SM S906B", address: plus, usbSerial: plus,
            wifiMACAddress: "12:f7:73:00:00:09"
        )
        XCTAssertEqual(model.pairedPhones.count, 1)
        XCTAssertEqual(model.pairedPhones[0].resolvedUSBSerial, plus)
        XCTAssertEqual(model.pairedPhones[0].resolvedWiFiAddress, "Android-3.local:5555")
    }

    // MARK: - Encrypted first

    func testDiscoveryKeepsTheEncryptedServiceOfAPhoneAnnouncingBoth() {
        for lines in [["_adb._tcp 192.168.68.58:5555", "_adb-tls-connect._tcp 192.168.68.58:41234"],
                      ["_adb-tls-connect._tcp 192.168.68.58:41234", "_adb._tcp 192.168.68.58:5555"]] {
            let output = lines.map { "adb-\(ultra)-defqta \($0)" }.joined(separator: "\n")
            let phones = ADBController.parseMDNSServices(output)
            XCTAssertEqual(phones.map(\.address), ["192.168.68.58:41234"])
        }
    }

    /// The lookup must return with the answer, well inside the wait for the
    /// encrypted service. It used to take a full second every time.
    func testLookingUpAnAnnouncedServiceReturnsWithTheAnswer() async throws {
        let name = "adb-TEST\(UUID().uuidString.prefix(8))-abcdef"
        let service = NetService(domain: "local.", type: "_adb-tls-connect._tcp.", name: name, port: 41234)
        service.publish()
        defer { service.stop() }
        var answer = BonjourResolver.Answer.noAnswer
        for _ in 0..<5 where answer == .noAnswer {
            answer = await Task.detached {
                BonjourResolver.resolve(instance: name, serviceType: "_adb-tls-connect._tcp")
            }.value
        }
        guard case .address(let address) = answer else { throw XCTSkip("Bonjour is unavailable on this Mac") }
        XCTAssertTrue(address.hasSuffix(":41234"))
        let start = Date()
        _ = await Task.detached {
            BonjourResolver.resolve(instance: name, serviceType: "_adb-tls-connect._tcp")
        }.value
        XCTAssertLessThan(Date().timeIntervalSince(start), AppModel.encryptedWiFiWait / 2)
    }

    func testLookingUpAMissingServiceGivesUp() async {
        let start = Date()
        let answer = await Task.detached {
            BonjourResolver.resolve(instance: "adb-GONE\(UUID().uuidString)", serviceType: "_adb._tcp", timeout: 0.2)
        }.value
        XCTAssertNotEqual(answer, .address(""))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testEncryptedConnectionReplacesASavedPort5555Address() async throws {
        try phone(at: "192.168.68.58:5555", serial: ultra)
        try phone(at: "192.168.68.58:41234", serial: ultra)
        let record = saved(ultra, address: "192.168.68.58:5555")
        let model = model([record])
        model.setDiscoveredPhonesForTesting([
            announced(ultra, "192.168.68.58:5555", encrypted: false),
            announced(ultra, "192.168.68.58:41234", encrypted: true)
        ])
        let address = await reconnect(model, record)
        XCTAssertEqual(address, "192.168.68.58:41234")
        XCTAssertEqual(model.pairedPhones[0].offersEncryptedWiFi, true)
        XCTAssertFalse(calls.contains { $0.contains("tcpip") })
    }

    func testReconnectWaitsForAnEncryptedServiceThatAppearsAMomentLater() async throws {
        try phone(at: "192.168.68.58:5555", serial: ultra)
        try phone(at: "192.168.68.58:41234", serial: ultra)
        var record = saved(ultra, address: "192.168.68.58:5555")
        record.offersEncryptedWiFi = true
        let model = model([record])
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            model.setDiscoveredPhonesForTesting([announced(ultra, "192.168.68.58:41234", encrypted: true)])
        }
        let address = await reconnect(model, record)
        XCTAssertEqual(address, "192.168.68.58:41234")
    }

    func testPort5555IsUsedWhenWirelessDebuggingIsOff() async throws {
        try phone(at: "192.168.68.58:5555", serial: ultra)
        var record = saved(ultra, address: "192.168.68.58:41234")
        record.offersEncryptedWiFi = true
        let model = model([record])
        let address = await reconnect(model, record)
        XCTAssertEqual(address, "192.168.68.58:5555")
        XCTAssertFalse(calls.contains { $0.contains("tcpip") })
    }

    func testAMissingEncryptedServiceIsWaitedForOnlyOnce() async throws {
        var record = saved(ultra, address: "192.168.68.58:5555")
        record.offersEncryptedWiFi = true
        let model = model([record])
        _ = await model.livePhone(for: record, allowSingleCandidate: false)
        XCTAssertNil(model.pairedPhones[0].offersEncryptedWiFi)
        let start = Date()
        _ = await model.livePhone(for: model.pairedPhones[0], allowSingleCandidate: false)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
    }

    func testAnUnpairedPhoneFallsBackAndIsNotAskedAgainRightAway() async throws {
        try phone(at: "192.168.68.58:5555", serial: ultra)
        let record = saved(ultra, address: "192.168.68.58:5555")
        let model = model([record])
        model.setDiscoveredPhonesForTesting([announced(ultra, "192.168.68.58:41234", encrypted: true)])
        var address = await reconnect(model, record)
        XCTAssertEqual(address, "192.168.68.58:5555")
        XCTAssertNotNil(model.pairedPhones[0].encryptedWiFiRefusedAt)

        try? FileManager.default.removeItem(at: directory.appendingPathComponent("calls"))
        address = await reconnect(model, model.pairedPhones[0])
        XCTAssertEqual(address, "192.168.68.58:5555")
        XCTAssertFalse(calls.contains("connect 192.168.68.58:41234"))

        model.noteEncryptedWiFi(worked: true, for: record.id)
        XCTAssertNil(model.pairedPhones[0].encryptedWiFiRefusedAt)
    }

    func testChoosingAnUnpairedPhoneStillConnectsOnPort5555() async throws {
        let flag = ExplicitSetupFlagSnapshot()
        defer { flag.restore() }
        flag.clear()
        try phone(at: "192.168.68.58:5555", serial: ultra)
        let record = saved(ultra, address: "192.168.68.58:5555")
        let model = model([record])
        model.setDiscoveredPhonesForTesting([announced(ultra, "192.168.68.58:41234", encrypted: true)])
        model.connect(record: record)
        let start = Date()
        while !model.hasActiveMirrorSession, Date().timeIntervalSince(start) < 12 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(model.selectedDevice.adbSerial, "192.168.68.58:5555")
        XCTAssertTrue(model.hasActiveMirrorSession)
        XCTAssertNil(model.activeError)
        model.stopMirroring()
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    func testDialOrder() {
        func order(avoid: Bool = false, legacy: Bool = true) -> [String] {
            AppModel.wifiDialOrder(
                live: "10.0.0.2:41234", authorized: nil, saved: "10.0.0.1:5555",
                avoidEncrypted: avoid, allowLegacyCompatibility: legacy
            )
        }
        XCTAssertEqual(order(), ["10.0.0.2:41234", "10.0.0.2:5555", "10.0.0.1:5555"])
        XCTAssertEqual(order(avoid: true), ["10.0.0.2:5555", "10.0.0.1:5555", "10.0.0.2:41234"])
        XCTAssertEqual(order(legacy: false), ["10.0.0.2:41234"])
    }

    func testDisconnectStillStopsAutomaticAttempts() async throws {
        try phone(at: "192.168.68.58:5555", serial: ultra)
        let record = saved(ultra, address: "192.168.68.58:5555")
        let model = model([record])
        let task = model.connectionCoordinator.beginAutomaticReconnectTask()
        let attempt = try XCTUnwrap(model.connectionCoordinator.beginAutomaticReconnect(recordID: record.id))
        model.connectionCoordinator.enterManualDisconnect()
        let outcome = await model.performAutomaticWirelessReconnect(
            record: record, taskGeneration: task, attemptGeneration: attempt
        )
        guard case .failed = outcome else { return XCTFail("connected after Disconnect") }
        XCTAssertFalse(calls.contains { $0.hasPrefix("connect") })
    }

    // MARK: - Port 5555 as a backup

    func testBackupOpensPort5555OnOlderPhonesAndKeepsTheEncryptedConnection() async throws {
        try phone(at: "192.168.68.61:41234", serial: plus, model: "SM-S906B", sdk: "33")
        try "adb-\(plus)-hT5ETJ _adb-tls-connect._tcp 192.168.68.61:41234"
            .write(to: directory.appendingPathComponent("mdns"), atomically: true, encoding: .utf8)
        let record = saved(plus, name: "SM-S906B", address: "192.168.68.61:41234")
        let address = await model([record]).addWiFiBackup(besides: "192.168.68.61:41234", record: record)
        XCTAssertEqual(address, "192.168.68.61:41234")
        XCTAssertTrue(calls.contains("-s 192.168.68.61:41234 tcpip 5555"))
    }

    func testBackupIsNotOpenedOnPhonesThatRestoreWirelessDebugging() async throws {
        try phone(at: "192.168.68.58:41234", serial: ultra, sdk: "37")
        let record = saved(ultra, address: "192.168.68.58:41234")
        let address = await model([record]).addWiFiBackup(besides: "192.168.68.58:41234", record: record)
        XCTAssertEqual(address, "192.168.68.58:41234")
        XCTAssertFalse(calls.contains { $0.contains("tcpip") })
    }

    // MARK: - Moving off port 5555 while adb still holds it

    func testAnIdlePort5555ConnectionGivesWayToAnEncryptedOne() {
        var record = saved(ultra, address: "192.168.68.58:5555")
        let model = model([record])
        XCTAssertFalse(model.shouldLookForEncryptedWiFi(insteadOf: "192.168.68.58:5555", for: record))
        model.setDiscoveredPhonesForTesting([announced(ultra, "192.168.68.58:41234", encrypted: true)])
        XCTAssertTrue(model.shouldLookForEncryptedWiFi(insteadOf: "192.168.68.58:5555", for: record))
        XCTAssertFalse(model.shouldLookForEncryptedWiFi(insteadOf: "192.168.68.58:41234", for: record))
        record.encryptedWiFiRefusedAt = Date()
        XCTAssertFalse(model.shouldLookForEncryptedWiFi(insteadOf: "192.168.68.58:5555", for: record))
    }
}
