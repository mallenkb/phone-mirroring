import AppKit
import XCTest
@testable import PhoneRelay

final class NotificationAuditTests: XCTestCase {
    @MainActor
    func testPollDropsStaleSerialAndDuplicateBanners() async {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        let forwarder = NotificationForwarder(model: model)
        model.selectedDevice.adbSerial = "A"
        let stale = await forwarder.currentDump(serial: "A") { serial in
            XCTAssertEqual(model.selectedDevice.adbSerial, serial)
            model.selectedDevice.adbSerial = "B"
            return "previous phone"
        }
        let current = await forwarder.currentDump(serial: "B") { _ in "current phone" }
        XCTAssertNil(stale)
        XCTAssertEqual(current, "current phone")
        let entry = NotificationForwarder.Entry(key: "id", pkg: "com.example.sms", title: "54321", text: "123456", flags: 0)
        XCTAssertEqual(NotificationForwarder.unseenForwardable([entry, entry], seen: []), [entry])
        XCTAssertTrue(NotificationForwarder.isLikelySecurityCode(title: entry.title, text: entry.text))
        XCTAssertFalse(NotificationForwarder.isLikelySecurityCode(title: entry.title, text: "Order 123456 shipped"))
    }

    @MainActor
    func testBusyHelperChecksBothPhonesAndReportsActivationFailure() async throws {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        model.latestAuthorizedADBDevices = ["A", "B"].map {
            AuthorizedADBDevice(serial: $0, product: "test", model: "test", isUSB: $0 == "B")
        }
        let activated = expectation(description: "Both phones receive activation")
        activated.expectedFulfillmentCount = 2
        let command: AppModel.HelperCommand = { args, timeout in
            var result = Tooling.RunResult(output: "", exitCode: 0, timedOut: false, launched: true)
            if args.contains("packages") {
                result.output = "package:" + AppModel.helperPackageName
            } else if args.contains("dumpsys") {
                result.output = AppModel.writeSecureSettingsPermission + ": granted=true"
            } else if args.contains("broadcast") {
                XCTAssertGreaterThan(timeout, 10)
                if args[1] == "B" { result.exitCode = 1 }
                activated.fulfill()
            } else {
                XCTFail("Unexpected helper command")
                result.exitCode = 1
            }
            return result
        }
        model.runHelperSetup(serial: "A", command: command)
        model.runHelperSetup(serial: "B", command: command)
        XCTAssertEqual(model.connectionCoordinator.helperPermissionCheckedSerials, ["A"])
        for _ in 0..<2 {
            guard let task = model.connectionCoordinator.helperSetupTask else { break }
            await task.value
        }
        await fulfillment(of: [activated], timeout: 2)
        XCTAssertEqual(model.connectionCoordinator.helperPermissionCheckedSerials, ["A", "B"])
        XCTAssertEqual(model.helperAppStatus, .failed("Android did not confirm helper startup"))
        XCTAssertNil(model.connectionCoordinator.helperSetupTask)
    }

    @MainActor
    func testLargeLauncherIconExtractsAndRemainsAvailableForReuse() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let resource = "res/mipmap-xxxhdpi/ic_launcher.png"
        let source = directory.appendingPathComponent(resource)
        let apk = directory.appendingPathComponent("fixture.apk")
        let destination = directory.appendingPathComponent("source-icon")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 512 * 3, bitsPerPixel: 24))
        let bytes = try XCTUnwrap(image.bitmapData)
        var state: UInt32 = 17
        for i in 0..<(512 * 512 * 3) {
            state = state &* 1664525 &+ 1013904223
            bytes[i] = UInt8(truncatingIfNeeded: state >> 24)
        }
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 512 * 1024)
        try png.write(to: source)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = directory
        zip.arguments = ["-q", apk.path, resource]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        XCTAssertTrue(NotificationForwarder.extractLauncherIcon(from: apk, to: destination))
        XCTAssertEqual(try Data(contentsOf: destination), png)
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        let forwarder = NotificationForwarder(model: model)
        let cache = ["fixture": destination]
        XCTAssertEqual(forwarder.cachedIcon(cache, key: "fixture"), destination)
        try FileManager.default.removeItem(at: destination)
        XCTAssertNil(forwarder.cachedIcon(cache, key: "fixture"))
    }
}
