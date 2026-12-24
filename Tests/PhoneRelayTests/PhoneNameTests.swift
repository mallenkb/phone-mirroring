import XCTest
@testable import PhoneRelay

final class PhoneNameTests: XCTestCase {
    private var root: URL!
    private var suite = ""

    override func setUpWithError() throws {
        suite = "PhoneRelayTests.names.\(UUID().uuidString)"
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        unsetenv("ANDROID_MIRROR_ADB_PATH")
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func record(
        _ id: String = "S26", model: String = "SM S948B", wifi: String = "192.0.2.8:5555"
    ) -> PairedPhoneRecord {
        PairedPhoneRecord(
            id: id, displayName: model, lastAddress: wifi, usbSerial: id,
            wifiAddress: wifi, firstPaired: .distantPast, lastConnected: .distantPast
        )
    }

    private func store() throws -> PairedPhoneStore {
        PairedPhoneStore(primaryDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)), suiteNames: [])
    }

    func testReadsTheNameSetOnThePhone() {
        func name(_ output: String) -> String? { AppModel.phoneName(in: output, model: "SM S948B") }
        XCTAssertEqual(name("Marlon's S26 Ultra\n\n\n\n"), "Marlon's S26 Ultra")
        XCTAssertEqual(name("null\n\nGalaxy S26 Ultra\n"), "Galaxy S26 Ultra", "falls back to the retail name")
        XCTAssertEqual(name("SM-S948B\nGalaxy S26 Ultra\n"), "Galaxy S26 Ultra", "a model code is not a name")
        XCTAssertNil(name("null\n\n\n"))
        XCTAssertNil(name(""))
        XCTAssertNil(name("cmd: Failure calling service settings\n"))
    }

    func testRecordsSavedBeforeNamesStillLoad() throws {
        let old = #"{"id":"S26","displayName":"SM S948B","lastAddress":"S26","firstPaired":0,"lastConnected":0}"#
        let loaded = try JSONDecoder().decode(PairedPhoneRecord.self, from: Data(old.utf8))
        XCTAssertEqual(loaded.title, "SM S948B")
    }

    @MainActor
    func testRenamingSurvivesRelaunchAndReconnectAndCanBeUndone() throws {
        let store = try store()
        var phone = record()
        phone.phoneName = "Marlon's S26 Ultra"
        let model = AppModel(startBackgroundServices: false, pairedPhones: [phone], store: store)
        model.select(record: phone)
        XCTAssertEqual(model.mirrorWindowDeviceTitle, "Marlon's S26 Ultra")

        model.renamePhone(id: "S26", to: "  Work   phone ")
        XCTAssertEqual(model.mirrorWindowDeviceTitle, "Work phone")
        XCTAssertEqual(model.connectionDeviceLabel, "Work phone")
        XCTAssertEqual(store.load().first?.title, "Work phone")
        XCTAssertEqual(model.selectedDevice.name, "SM S948B", "the model still identifies the phone")
        XCTAssertEqual(model.pairedPhones.first?.displayName, "SM S948B")

        model.touchPairedPhone(
            id: "S26", displayName: "SM_S948B", address: "192.0.2.9:5555",
            usbSerial: "S26", wifiAddress: "192.0.2.9:5555"
        )
        XCTAssertEqual(model.pairedPhones.map(\.title), ["Work phone"])

        model.renamePhone(id: "S26", to: "   ")
        XCTAssertEqual(model.pairedPhones.first?.title, "Marlon's S26 Ultra")
        XCTAssertNil(model.pairedPhones.first?.customName)
    }

    func testNamesAreDroppedWhenAnotherModelTakesTheEntry() {
        var phone = record()
        phone.phoneName = "Marlon's S26 Ultra"
        phone.customName = "Work phone"
        let swapped = PairedPhoneStore().touch(
            [phone], id: "S26", displayName: "SM S906B", address: "192.0.2.7:5555"
        )
        XCTAssertEqual(swapped.map(\.title), ["SM S906B"])
        let unnamed = PairedPhoneStore().touch(
            [phone], id: "S26", displayName: "Android device", address: "192.0.2.7:5555"
        )
        XCTAssertEqual(unnamed.map(\.title), ["Work phone"], "a missing model says nothing about the phone")
    }

    func testTwoPhonesOfTheSameModelKeepTheirOwnNames() {
        var work = record("A", wifi: "192.0.2.1:5555")
        work.customName = "Work"
        var home = record("B", wifi: "192.0.2.2:5555")
        home.customName = "Home"
        func title(_ serial: String?, id: String = "?") -> String? {
            var device = MirrorDevice.demo
            device = MirrorDevice(
                id: id, name: "SM S948B", model: "", battery: 0, isCharging: false,
                network: "Wi-Fi", lastSeen: .now, states: [], adbSerial: serial
            )
            return AppModel.savedPhone(for: device, in: [work, home])?.title
        }
        XCTAssertEqual(title("192.0.2.2:5555"), "Home")
        XCTAssertEqual(title("A"), "Work")
        XCTAssertNil(title("192.0.2.3:5555"), "don't pick one by model")
    }

    @MainActor
    func testNameIsReadFromTheConnectedPhoneOnly() async throws {
        let adb = root.appendingPathComponent("adb")
        try """
        #!/bin/sh
        [ "$2" = "192.0.2.8:5555" ] && [ "$3" = "shell" ] && printf "Marlon's S26 Ultra\\n\\n\\n\\n"
        exit 0
        """.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        setenv("ANDROID_MIRROR_ADB_PATH", adb.path, 1)
        let model = AppModel(
            startBackgroundServices: false,
            pairedPhones: [record(), record("S22", model: "SM S906B", wifi: "192.0.2.7:5555")],
            store: try store()
        )
        model.refreshPhoneName(serial: "192.0.2.8:5555")
        for _ in 0..<300 where model.pairedPhones[0].phoneName == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.pairedPhones.map(\.title), ["Marlon's S26 Ultra", "SM S906B"])
    }

    @MainActor
    func testDiagnosticsKnowEveryNameToRedact() throws {
        var phone = record()
        phone.phoneName = "Marlon's S26 Ultra"
        phone.customName = "Work phone"
        let model = AppModel(startBackgroundServices: false, pairedPhones: [phone], store: try store())
        let names = model.diagnosticsBundleContents().deviceNames
        for name in ["Marlon's S26 Ultra", "Work phone", "SM S948B"] {
            XCTAssertTrue(names.contains(name), name)
        }
    }

    /// Text inside the phone window once pushed it wider than the picture,
    /// which left black bars on both sides.
    @MainActor
    func testTextInThePhoneWindowNeverChangesItsSize() async throws {
        let long = "Marlon's extremely long phone name for the office, spare"
        let changes: [(String, (AppModel, MirrorRenderView) -> Void)] = [
            ("phone name", { model, _ in model.renamePhone(id: "S26", to: "Marlon's S26 Ultra") }),
            ("long name", { model, _ in model.renamePhone(id: "S26", to: long) }),
            ("locked", { _, view in view.setDeviceLocked(true) }),
            ("notice", { model, _ in
                model.transferActivity = .init(phase: .failed, title: long, detail: long)
            })
        ]
        for isSmallest in [false, true] {
            let model = AppModel(startBackgroundServices: false, pairedPhones: [record()], store: try store())
            model.select(record: record())
            let controller = MirrorContentWindowController(
                model: model, session: MirrorSession(model: model, serial: "S26")
            )
            let window = try XCTUnwrap(controller.window)
            defer { window.delegate = nil; controller.close() }
            window.alphaValue = 0
            window.orderFront(nil)
            controller.setStreamSize(width: 498, height: 1080)
            if isSmallest { for _ in 0..<8 { controller.scaleWindow(by: 0.8) } }
            let render = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? MirrorRenderView }.first)
            let size = window.frame.size
            for (what, change) in changes {
                change(model, render)
                try await Task.sleep(nanoseconds: 100_000_000)
                window.layoutIfNeeded()
                XCTAssertEqual(window.frame.width, size.width, accuracy: 0.5, what)
                XCTAssertEqual(window.frame.height, size.height, accuracy: 0.5, what)
                XCTAssertEqual(render.bounds.width / render.bounds.height, 498.0 / 1080, accuracy: 0.01, what)
            }
        }
    }
}
