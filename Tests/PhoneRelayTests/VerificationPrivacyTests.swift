import Foundation
import XCTest
@testable import PhoneRelay

final class VerificationPrivacyTests: XCTestCase {
    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func contents(_ log: String) -> DiagnosticsBundleService.Contents {
        .init(logText: log, connectionSummary: "verification", appVersion: "test", serials: [], deviceNames: [])
    }

    #if DEBUG
    func testPairTimeoutKeepsCodeOutOfLogAndExport() throws {
        let dir = try scratch()
        let tool = dir.appendingPathComponent("adb")
        try "#!/bin/sh\nexec /bin/sleep 3\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let old = getenv("ANDROID_MIRROR_ADB_PATH").map { String(cString: $0) }
        setenv("ANDROID_MIRROR_ADB_PATH", tool.path, 1)
        defer {
            if let old { setenv("ANDROID_MIRROR_ADB_PATH", old, 1) }
            else { unsetenv("ANDROID_MIRROR_ADB_PATH") }
        }
        let code = "853196"
        let output = ADBController().run(["pair", "192.0.2.7:12345", code], timeout: 0.2)
        XCTAssertTrue(output.contains("timed out"))
        XCTAssertFalse(output.contains(code))
        let marker = "PairCheck-" + UUID().uuidString
        Logger.log(marker + " " + output)
        Logger.flushForTesting()
        let log = try String(contentsOf: Logger.logURL, encoding: .utf8)
        let line = try XCTUnwrap(log.components(separatedBy: marker).last)
        XCTAssertTrue(log.contains(marker))
        XCTAssertFalse(line.contains(code))
        let zip = dir.appendingPathComponent("bundle.zip")
        try DiagnosticsBundleService.writeBundle(contents(marker + line), to: zip)
        let extracted = Tooling.runResult("unzip", arguments: ["-p", zip.path, "PhoneRelay-redacted.log"])
        XCTAssertTrue(extracted.succeeded)
        XCTAssertTrue(extracted.output.contains(marker))
        XCTAssertFalse(extracted.output.contains(code))
    }

    #endif

    func testInterruptArchivePreservesExistingZIP() throws {
        let zip = try scratch().appendingPathComponent("original.zip")
        try DiagnosticsBundleService.writeBundle(contents("original"), to: zip)
        let original = try Data(contentsOf: zip)
        XCTAssertFalse(original.isEmpty)
        var interrupted = false
        XCTAssertThrowsError(try DiagnosticsBundleService.writeBundle(contents("updated"), to: zip) { process in
            try process.run()
            process.terminate()
            process.waitUntilExit()
            interrupted = process.terminationReason == .uncaughtSignal
        })
        XCTAssertTrue(interrupted)
        XCTAssertEqual(try Data(contentsOf: zip), original)
    }

    @MainActor
    func testOptOutCancelsDeniedPermissionRetry() async throws {
        let key = AppModel.notificationForwardingDefaultsKey
        let old = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(old, forKey: key) }
        var requests = 0
        let model = AppModel(startBackgroundServices: false, pairedPhones: [],
                             notificationAuthorizationRequester: { reply in
            requests += 1
            reply(requests > 1, nil)
        })
        model.notificationForwardingEnabled = true
        for _ in 0..<100 where model.notificationAuthorizationRecheck == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let retry = try XCTUnwrap(model.notificationAuthorizationRecheck)
        XCTAssertFalse(model.notificationForwardingEnabled)
        model.notificationForwardingEnabled = true
        model.notificationForwardingEnabled = false
        await retry.value
        for _ in 0..<100 where !model.notificationPermissionGrantedForOnboarding {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        if ProcessInfo.processInfo.environment["PHONERELAY_PRIVACY_AUDIT_FULL"] == "1" {
            try await Task.sleep(nanoseconds: 21_000_000_000)
        }
        XCTAssertTrue(retry.isCancelled)
        XCTAssertEqual(requests, 2)
        XCTAssertTrue(model.notificationPermissionGrantedForOnboarding)
        XCTAssertFalse(model.notificationForwardingEnabled)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key))
    }
}
