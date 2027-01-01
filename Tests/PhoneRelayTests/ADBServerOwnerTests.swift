import XCTest
@testable import PhoneRelay

/// An adb server started by another tool while Phone Relay was closed blocks
/// every Wi-Fi connect (INVARIANTS.md rule 8).
final class ADBServerOwnerTests: XCTestCase {
    private let serverArguments = ["adb", "-L", "tcp:5038", "fork-server", "server", "--reply-fd", "4"]

    private func verdict(_ arguments: [String], _ environment: [String]) -> ADBServerOwner.Verdict {
        ADBServerOwner.verdict(for: .init(
            arguments: arguments, hasEnvironment: !environment.isEmpty,
            marked: environment.contains("PHONE_RELAY_ADB_OWNER=1")
        ), port: "5038")
    }

    func testOnlyAnUnmarkedServerOnOurPortBelongsToSomethingElse() {
        XCTAssertEqual(verdict(serverArguments, ["HOME=/Users/x", "CODEX_SHELL=1"]), .other)
        XCTAssertEqual(verdict(serverArguments, ["HOME=/Users/x", "PHONE_RELAY_ADB_OWNER=1"]), .phoneRelay)
        // Another port, a client command, and an unreadable environment.
        XCTAssertEqual(verdict(["adb", "-L", "tcp:5037", "fork-server", "server"], ["HOME=/Users/x"]), .unknown)
        XCTAssertEqual(verdict(["adb", "-P", "5038", "devices"], ["HOME=/Users/x"]), .unknown)
        XCTAssertEqual(verdict(serverArguments, []), .unknown)
    }

    func testEveryADBProcessWeLaunchIsMarked() {
        XCTAssertEqual(Tooling.processEnvironment(for: "adb")?[ADBServerOwner.markerName], "1")
    }

    func testReadsArgumentsAndEnvironmentOfARealProcess() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 5; true", "tcp:5038"]
        process.environment = ["PHONE_RELAY_ADB_OWNER": "1"]
        try process.run()
        defer { process.terminate() }
        let details = try XCTUnwrap(ADBServerOwner.details(of: process.processIdentifier))
        XCTAssertEqual(details.arguments.last, "tcp:5038")
        XCTAssertEqual(details.arguments.count, 4)
        XCTAssertTrue(details.marked)
    }

    func testParsesTheKernelLayout() {
        var bytes = withUnsafeBytes(of: Int32(2)) { Array($0) }
        bytes += Array("/x/adb\0\0\0\0adb\0server\0A=1\0B=2\0\0junk\0".utf8)
        XCTAssertEqual(
            ADBServerOwner.parse(bytes),
            .init(arguments: ["adb", "server"], hasEnvironment: true, marked: false)
        )
        XCTAssertNil(ADBServerOwner.parse([1, 0]))
    }

    func testOnlyAnUnambiguousPrivatePortListenerQualifies() {
        XCTAssertEqual(ADBServerOwner.listenerPID(in: "p42\ncadb\n"), 42)
        XCTAssertNil(ADBServerOwner.listenerPID(in: "p42\ncadb-helper\n"))
        XCTAssertNil(ADBServerOwner.listenerPID(in: "p42\ncadb\np43\ncadb\n"))
        XCTAssertNil(ADBServerOwner.listenerPID(in: ""))
    }

    func testChangedOwnerPreventsQueuedRestart() throws {
        let fake = try FakeADB(script: """
        #!/bin/sh
        echo "$@" >> "$ADB_FAKE_LOG"
        """)
        defer { fake.cleanup() }
        let original = ADBController.replaceableServerPID
        defer { ADBController.replaceableServerPID = original }
        ADBController.replaceableServerPID = { 43 }
        XCTAssertFalse(ADBController.stopServerForRecovery(expectedPID: 42))
        let calls = (try? String(contentsOf: fake.log, encoding: .utf8)) ?? ""
        XCTAssertFalse(calls.contains("kill-server"))
    }

    func testVerificationRequiresAUsableDeviceList() {
        let header = "List of devices attached\n\n"
        XCTAssertTrue(AppModel.validDeviceList(.init(output: header, exitCode: 0, timedOut: false, launched: true)))
        XCTAssertFalse(AppModel.validDeviceList(.init(output: "", exitCode: 0, timedOut: false, launched: true)))
        XCTAssertFalse(AppModel.validDeviceList(.init(output: header, exitCode: 1, timedOut: false, launched: true)))
        XCTAssertFalse(AppModel.validDeviceList(.init(output: header, exitCode: 0, timedOut: true, launched: true)))
    }

    func testRecognizesOtherCopiesOfPhoneRelay() {
        XCTAssertTrue(ADBServerOwner.isPhoneRelay(bundleID: "com.mallenkb.PhoneRelay.macOS", executableName: nil))
        XCTAssertTrue(ADBServerOwner.isPhoneRelay(bundleID: nil, executableName: "PhoneRelayBinary"))
        XCTAssertFalse(ADBServerOwner.isPhoneRelay(bundleID: "com.openai.codex", executableName: "codex"))
    }

    // MARK: - Launch

    private func callsDuringFirstCommands(serverPID: pid_t?) throws -> [String] {
        let fake = try FakeADB(script: """
        #!/bin/sh
        echo "$@" >> "$ADB_FAKE_LOG"
        """)
        defer { fake.cleanup() }
        let primes = ADBController.primesServerBeforeFirstCommand
        let finder = ADBController.replaceableServerPID
        defer {
            ADBController.primesServerBeforeFirstCommand = primes
            ADBController.replaceableServerPID = finder
        }
        _ = ADBController().run(["kill-server"], timeout: 2)   // resets the warm-up state
        try FileManager.default.removeItem(at: fake.log)
        ADBController.primesServerBeforeFirstCommand = true
        ADBController.checksServerOwnerOnNextPrime = true
        ADBController.replaceableServerPID = { serverPID }

        _ = ADBController().run(["devices", "-l"], timeout: 2)
        _ = ADBController().run(["kill-server"], timeout: 2)
        _ = ADBController().run(["devices", "-l"], timeout: 2)
        return try String(contentsOf: fake.log, encoding: .utf8)
            .split(whereSeparator: \.isNewline).map(String.init)
    }

    func testLaunchReplacesAServerStartedElsewhereOnlyOnce() throws {
        XCTAssertEqual(
            try callsDuringFirstCommands(serverPID: 4242),
            ["kill-server", "start-server", "devices -l",
             "kill-server", "start-server", "devices -l"]
        )
    }

    func testLaunchKeepsOurOwnServer() throws {
        XCTAssertEqual(
            try callsDuringFirstCommands(serverPID: nil),
            ["start-server", "devices -l", "kill-server", "start-server", "devices -l"]
        )
    }

    // MARK: - After "No route to host"

    /// Every address is blocked until the server restarts. Then the encrypted
    /// one is refused and only port 5555 answers.
    private static let blockedServerScript = """
    #!/bin/sh
    echo "$@" >> "$ADB_FAKE_LOG"
    restarted="$ADB_FAKE_LOG.restarted"
    case "$*" in
      kill-server) touch "$restarted" ;;
      devices*) echo "List of devices attached" ;;
      connect*)
        if [ ! -f "$restarted" ]; then echo "failed to connect to '$2': No route to host"
        elif [ "${2##*:}" = 5555 ]; then echo "connected to $2"
        else echo "failed to connect to '$2': Connection refused"; fi ;;
      *wifi-adb-ok*) echo wifi-adb-ok ;;
      *serialno*) echo SERIAL1 ;;
    esac
    """

    @MainActor
    private func dialThroughBlockedServer(
        serverPID: pid_t?,
        configure: (AppModel) -> Void = { _ in }
    ) async throws -> (address: String?, calls: [String]) {
        let fake = try FakeADB(script: Self.blockedServerScript)
        defer { fake.cleanup() }
        let finder = ADBController.replaceableServerPID
        ADBController.replaceableServerPID = { serverPID }
        // The app has always spent its launch check before it dials.
        ADBController.checksServerOwnerOnNextPrime = false
        defer { ADBController.replaceableServerPID = finder }
        let isolated = IsolatedPairedPhoneStore()
        defer { isolated.cleanup() }
        let legacySetting = UserDefaults.standard.object(forKey: AppModel.legacyWirelessCompatibilityDefaultsKey)
        defer { UserDefaults.standard.set(legacySetting, forKey: AppModel.legacyWirelessCompatibilityDefaultsKey) }

        let record = PairedPhoneRecord(
            id: "SERIAL1", displayName: "Test phone", lastAddress: "127.0.0.1:38505",
            usbSerial: "SERIAL1", wifiAddress: "127.0.0.1:38505",
            firstPaired: Date(), lastConnected: Date()
        )
        let model = AppModel(startBackgroundServices: false, pairedPhones: [record], store: isolated.store)
        model.legacyWirelessCompatibilityEnabled = true
        configure(model)
        let result = await model.dialSavedPhone(
            record, live: nil, authorizedAddress: nil, includeSavedAddress: true, attempts: 1
        )
        let calls = try String(contentsOf: fake.log, encoding: .utf8)
            .split(whereSeparator: \.isNewline).map(String.init)
        return (result.connectedAddress, calls)
    }

    @MainActor
    func testBlockedServerIsReplacedAndPort5555StillGetsItsTurn() async throws {
        let (address, calls) = try await dialThroughBlockedServer(serverPID: 4242)
        XCTAssertEqual(address, "127.0.0.1:5555")
        XCTAssertEqual(calls.filter { $0 == "kill-server" }.count, 1)
        XCTAssertEqual(calls.filter { $0.hasPrefix("connect") }, [
            "connect 127.0.0.1:38505", "connect 127.0.0.1:5555",
            "connect 127.0.0.1:38505", "connect 127.0.0.1:5555"
        ])
    }

    @MainActor
    func testOurOwnServerIsNotRestartedForNoRoute() async throws {
        let (address, calls) = try await dialThroughBlockedServer(serverPID: nil)
        XCTAssertNil(address)
        XCTAssertFalse(calls.contains("kill-server"))
    }

    @MainActor
    func testServerIsNeverRestartedDuringAMirror() async throws {
        let (address, calls) = try await dialThroughBlockedServer(serverPID: 4242) { $0.isMirroring = true }
        XCTAssertNil(address)
        XCTAssertFalse(calls.contains("kill-server"))
    }

    @MainActor
    func testServerIsNotRestartedAgainSoonAfterwards() async throws {
        let (address, calls) = try await dialThroughBlockedServer(serverPID: 4242) {
            $0.lastADBDaemonRecoveryAt = Date()
        }
        XCTAssertNil(address)
        XCTAssertFalse(calls.contains("kill-server"))
    }
}
