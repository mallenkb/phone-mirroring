import Combine
import XCTest
@testable import PhoneRelay

/// Phone Files must never act on a phone other than the one it is listing.
final class PhoneFilesOtherPhoneTests: XCTestCase {
    private var root: URL!
    private var log: URL { root.appendingPathComponent("calls") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhoneRelayTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let adb = root.appendingPathComponent("adb")
        try "#!/bin/sh\necho \"$@\" >> \"\(root.path)/calls\"\nexit 1\n"
            .write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        setenv("ANDROID_MIRROR_ADB_PATH", adb.path, 1)
    }

    override func tearDown() {
        unsetenv("ANDROID_MIRROR_ADB_PATH")
        try? FileManager.default.removeItem(at: root)
    }

    private func calls() -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    @MainActor
    private final class Phone {
        var serial: String? = "S22"
        var name = "Galaxy S22+"
        let changes = PassthroughSubject<Void, Never>()
    }

    @MainActor
    private func browser(_ phone: Phone) async throws -> FileBrowserModel {
        let model = FileBrowserModel(
            serialProvider: { phone.serial },
            deviceSummaryProvider: { (phone.name, "Wi-Fi") },
            // The S22 is also reachable at this Wi-Fi address.
            phoneIdentityProvider: { $0 == "192.0.2.7:5555" ? "S22" : $0 },
            phoneChanges: phone.changes.eraseToAnyPublisher()
        )
        model.refresh()
        try await waitUntil { model.listedPhone != nil }
        return model
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition())
    }

    @MainActor
    func testEveryFileActionStopsOnAnotherPhone() async throws {
        let phone = Phone()
        let model = try await browser(phone)
        // Loading also looks ahead at the sidebar places; let that finish.
        var previous = -1
        while previous != calls().count {
            previous = calls().count
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        phone.serial = "S26"
        phone.name = "Galaxy S26 Ultra"
        XCTAssertEqual(model.otherConnectedPhone?.name, "Galaxy S26 Ultra")
        XCTAssertFalse(model.canUseListedFiles)
        XCTAssertNil(model.thumbnailContext)

        let photo = PhoneFileEntry(name: "IMG_1.jpg", kind: .file, modifiedText: "")
        let folder = PhoneFileEntry(name: "Camera", kind: .directory, modifiedText: "")
        let drag = PhoneEntryTransfer(serial: "S26", remotePath: "/sdcard/IMG_1.jpg", isDirectory: false)
        let actions: [(String, @MainActor () -> Void)] = [
            ("delete", { model.delete([photo]) }),
            ("rename", { model.rename(photo, to: "b.jpg") }),
            ("download", { model.download([photo]) }),
            ("open file", { model.open(photo) }),
            ("open folder", { model.open(folder) }),
            ("preview", { model.preview(photo) }),
            ("new folder", { model.createFolder(named: "New") }),
            ("copy in", { model.pushFiles([URL(fileURLWithPath: "/etc/hosts")]) }),
            ("copy into folder", { model.pushFiles([URL(fileURLWithPath: "/etc/hosts")], intoSubfolder: folder) }),
            ("move", { model.relocate(drag, into: folder, copy: false) })
        ]
        let path = model.path
        for (name, action) in actions {
            model.errorMessage = nil
            action()
            XCTAssertEqual(model.errorMessage?.hasPrefix("Nothing was changed."), true, name)
            XCTAssertFalse(model.isBusy, name)
            XCTAssertEqual(model.path, path, name)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(calls().count, previous, "no command may reach either phone")
        XCTAssertEqual(model.dragPayload(for: photo).serial, "S22", "a drag still names the phone it came from")

        model.showConnectedPhone()
        try await waitUntil { model.listedPhone?.identity == "S26" }
        XCTAssertNil(model.otherConnectedPhone)
        XCTAssertTrue(model.canUseListedFiles)
    }

    @MainActor
    func testSamePhoneMovingToWiFiKeepsWorking() async throws {
        let phone = Phone()
        let model = try await browser(phone)
        phone.serial = "192.0.2.7:5555"
        XCTAssertNil(model.otherConnectedPhone)
        XCTAssertTrue(model.canUseListedFiles)
        phone.serial = nil
        XCTAssertNil(model.otherConnectedPhone, "disconnected is its own state")
    }

    @MainActor
    func testWindowHearsAboutASwitch() async throws {
        let phone = Phone()
        let model = try await browser(phone)
        var updates = 0
        let cancellable = model.objectWillChange.sink { updates += 1 }
        defer { cancellable.cancel() }
        phone.serial = "S26"
        phone.changes.send()
        try await waitUntil { updates > 0 }
        XCTAssertEqual(model.listedPhone?.identity, "S22", "the list waits for the user to reload")
    }

    func testIdentityJoinsRoutesAndRefusesToGuess() {
        func record(_ id: String, usb: String?, wifi: String?) -> PairedPhoneRecord {
            PairedPhoneRecord(
                id: id, displayName: id, lastAddress: wifi ?? usb ?? id, usbSerial: usb,
                wifiAddress: wifi, firstPaired: .distantPast, lastConnected: .distantPast
            )
        }
        let s22 = record("a", usb: "R5S22", wifi: "192.0.2.7:5555")
        let s26 = record("b", usb: "R5S26", wifi: "192.0.2.8:5555")
        func identity(_ serial: String, _ records: [PairedPhoneRecord]) -> String {
            AppModel.phoneIdentity(forSerial: serial, in: records)
        }
        XCTAssertEqual(identity("R5S22", [s22, s26]), identity("192.0.2.7:5555", [s22, s26]))
        XCTAssertNotEqual(identity("R5S22", [s22, s26]), identity("R5S26", [s22, s26]))
        XCTAssertEqual(identity("unknown", [s22, s26]), "unknown")
        // Two saved phones claiming one address: don't pick either.
        let reused = record("c", usb: "R5S99", wifi: "192.0.2.7:5555")
        XCTAssertEqual(identity("192.0.2.7:5555", [s22, reused]), "192.0.2.7:5555")
    }

    func testBannerNames() {
        XCTAssertEqual(
            OtherPhoneBanner.title(listed: "Galaxy S22+", connected: "Galaxy S26 Ultra"),
            "These files are on your Galaxy S22+"
        )
        XCTAssertEqual(OtherPhoneBanner.shortName("Galaxy S26 Ultra"), "S26 Ultra")
        XCTAssertEqual(OtherPhoneBanner.shortName("Pixel 10"), "Pixel 10")
    }
}
