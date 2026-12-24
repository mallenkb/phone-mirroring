import AppKit
import XCTest
@testable import PhoneRelay

/// Closing the phone window keeps the app in the menu bar, and nothing but
/// the user may bring the phone back.
final class PhoneWindowCloseTests: XCTestCase {
    private var fake: FakeADB!
    private var setupFlag: ExplicitSetupFlagSnapshot!

    override func setUpWithError() throws {
        fake = try FakeADB(script: "#!/bin/sh\necho \"$@\" >> \"$ADB_FAKE_LOG\"\nexit 1\n")
        setupFlag = ExplicitSetupFlagSnapshot()
        setupFlag.clear()
    }

    override func tearDown() {
        setupFlag.restore()
        fake.cleanup()
    }

    private let record = PairedPhoneRecord(
        id: "S22", displayName: "Galaxy S22+", lastAddress: "192.0.2.7:5555",
        firstPaired: Date(timeIntervalSince1970: 100), lastConnected: Date(timeIntervalSince1970: 200)
    )

    private func device(_ serial: String, usb: Bool) -> AuthorizedADBDevice {
        AuthorizedADBDevice(serial: serial, product: "", model: "SM-S906B", isUSB: usb)
    }

    @MainActor
    private func makeModel() -> AppModel {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [record])
        model.selectedDevice.adbSerial = record.lastAddress
        return model
    }

    @MainActor
    func testNothingAutomaticReopensAClosedPhone() async {
        let model = makeModel()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        model.registerConnectionWindow(window)
        model.closePhoneWindowToMenuBar()
        XCTAssertTrue(model.isPhoneWindowClosed)
        XCTAssertTrue(model.isAutoReconnectSuppressedForManualDisconnect)

        // Plugging in and Wi-Fi coming back both resume a plain Disconnect.
        await model.handleManualDisconnectPause(authorized: [])
        await model.handleManualDisconnectPause(authorized: [device("S22", usb: true)])
        await model.handleManualDisconnectPause(
            authorized: [device("S22", usb: true), device(record.lastAddress, usb: false)]
        )
        model.launchNativeMirror(serial: "S22")
        model.showConnectionWindow()
        XCTAssertTrue(model.isPhoneWindowClosed)
        XCTAssertFalse(model.isMirroring)
        XCTAssertNil(model.mirrorSession)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testReopeningResumesTheMirror() {
        let model = makeModel()
        model.closePhoneWindowToMenuBar()
        XCTAssertTrue(model.isAutoConnectPausedForSession(record: record))
        model.reopenPhoneWindow()
        XCTAssertFalse(model.isPhoneWindowClosed)
        XCTAssertFalse(model.isAutoReconnectSuppressedForManualDisconnect)
        XCTAssertFalse(model.isAutoConnectPausedForSession(record: record))
    }

    @MainActor
    func testReopeningKeepsADisconnectedPhoneDisconnected() async {
        let model = makeModel()
        model.stopMirroring()
        model.closePhoneWindowToMenuBar()
        await model.handleManualDisconnectPause(authorized: [device("S22", usb: true)])
        model.reopenPhoneWindow()
        XCTAssertFalse(model.isPhoneWindowClosed)
        XCTAssertTrue(model.isAutoReconnectSuppressedForManualDisconnect)
        // The cable plugged in while closed isn't treated as new afterwards.
        await model.handleManualDisconnectPause(authorized: [device("S22", usb: true)])
        XCTAssertTrue(model.isAutoReconnectSuppressedForManualDisconnect)
    }

    @MainActor
    func testClosingWhileConnectingLeavesNothingStuck() {
        let model = makeModel()
        model.isPairing = true
        model.isRecoveringConnection = true
        model.isAwaitingReconnect = true
        model.closePhoneWindowToMenuBar()
        XCTAssertFalse(model.isPairing)
        XCTAssertFalse(model.isPerformingMirrorHandoffOrRecovery)
    }

    @MainActor
    func testConnectingFromSettingsCountsAsReopening() {
        let model = makeModel()
        model.closePhoneWindowToMenuBar()
        model.resumeDiscoveryAfterManualConnect()
        XCTAssertFalse(model.isPhoneWindowClosed)
    }

    // MARK: - Unplug notice

    @MainActor
    func testUnplugNoticeIsForTheMirroredPhoneOncePerPlugIn() {
        let model = makeModel()
        let wifi = device(record.lastAddress, usb: false)
        func poll(_ devices: [AuthorizedADBDevice]) { model.recordADBHealth("", authorizedDevices: devices) }

        poll([wifi, device("OTHER", usb: true)])
        XCTAssertFalse(model.showUnplugNoticeIfPluggedIn(mirrorSerial: wifi.serial))
        XCTAssertNil(model.transferActivity, "another phone's cable is not this phone's")

        poll([wifi, device("S22", usb: true)])
        XCTAssertTrue(model.showUnplugNoticeIfPluggedIn(mirrorSerial: wifi.serial))
        XCTAssertEqual(model.transferActivity?.title, "You can unplug now")

        model.transferActivity = nil
        XCTAssertTrue(model.showUnplugNoticeIfPluggedIn(mirrorSerial: wifi.serial))
        XCTAssertNil(model.transferActivity, "said once already")

        poll([wifi])
        poll([wifi, device("S22", usb: true)])
        model.showUnplugNoticeIfPluggedIn(mirrorSerial: wifi.serial)
        XCTAssertEqual(model.transferActivity?.phase, .safeToUnplug)
    }

    @MainActor
    func testUnplugNoticeWaitsForARunningTransfer() {
        let model = makeModel()
        model.recordADBHealth("", authorizedDevices: [device("S22", usb: true)])
        model.transferActivity = .init(phase: .copying, title: "Copying file", detail: "")
        XCTAssertFalse(model.showUnplugNoticeIfPluggedIn(mirrorSerial: record.lastAddress))
        XCTAssertEqual(model.transferActivity?.phase, .copying)
        model.transferActivity = nil
        XCTAssertTrue(model.showUnplugNoticeIfPluggedIn(mirrorSerial: record.lastAddress))
    }

    // MARK: - Screenshot message

    @MainActor
    func testAFailedScreenshotNeverClaimsSuccess() async throws {
        let model = makeModel()
        model.takeScreenshot()
        XCTAssertNil(model.captureCue)
        for _ in 0..<200 where model.activeError == nil {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(model.activeError?.title, "Screenshot failed")
        XCTAssertNil(model.captureCue)
    }
}

/// Runs the upload's file commands inside a temporary folder standing in for
/// the phone's storage.
final class DropCollisionTests: XCTestCase {
    private var root: URL!
    private var fake: FakeADB!
    private var downloads: URL { root.appendingPathComponent("sdcard/Download") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneRelayTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        fake = try FakeADB(script: """
        #!/bin/sh
        cd "\(root.path)" || exit 9
        echo "$@" >> "$ADB_FAKE_LOG"
        shift 2
        case "$1" in
          shell) shift
            case "$1" in
              readlink) printf '%s\\n' "$3" | tr -d "'" ;;
              content) exit 0 ;;
              *) printf '%s\\n' "$*" | sed 's|/sdcard/|./sdcard/|g' | /bin/sh ;;
            esac ;;
          push) cp "$2" ".$3" ;;
        esac
        """)
    }

    override func tearDown() {
        fake.cleanup()
        try? FileManager.default.removeItem(at: root)
    }

    private func macFile(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func onPhone(_ name: String) throws -> String {
        try String(contentsOf: downloads.appendingPathComponent(name), encoding: .utf8)
    }

    @MainActor
    private func drop(_ files: [URL]) async throws -> AppModel.TransferActivity {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        model.selectedDevice.adbSerial = "S22"
        model.handleDroppedFiles(files)
        for _ in 0..<400 {
            if let activity = model.transferActivity, !activity.isInProgress { return activity }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw CocoaError(.fileWriteUnknown)
    }

    @MainActor
    func testDropSkipsATakenNameAndSendsTheRest() async throws {
        try "on the phone".write(to: downloads.appendingPathComponent("photo.jpg"), atomically: true, encoding: .utf8)
        let notice = try await drop([macFile("photo.jpg", "from the Mac"), macFile("notes.txt", "new")])
        XCTAssertEqual(try onPhone("photo.jpg"), "on the phone")
        XCTAssertEqual(try onPhone("notes.txt"), "new")
        // The media scan runs after the notice. Let it finish here, or it
        // lands in the next test's adb log.
        for _ in 0..<200 where !((try? String(contentsOf: fake.log, encoding: .utf8)) ?? "").contains("scan_volume") {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(notice.phase, .skipped)
        XCTAssertEqual(notice.title, "Copied 1 file to Download")
        XCTAssertEqual(notice.detail, "Skipped photo.jpg, already in Downloads")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: downloads.path).sorted(), ["notes.txt", "photo.jpg"]
        )
    }

    @MainActor
    func testDropOfOnlyATakenNameSaysSo() async throws {
        try "on the phone".write(to: downloads.appendingPathComponent("photo.jpg"), atomically: true, encoding: .utf8)
        let notice = try await drop([macFile("photo.jpg", "from the Mac")])
        XCTAssertEqual(try onPhone("photo.jpg"), "on the phone")
        XCTAssertEqual(notice.title, "Already in Downloads")
        XCTAssertEqual(notice.detail, "Rename photo.jpg to send it")
    }
}
