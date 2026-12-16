import Foundation
import XCTest
@testable import PhoneRelay

#if DEBUG
final class CaptureTransferAuditTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var previousADB: String?

    override func setUpWithError() throws {
        previousADB = getenv("ANDROID_MIRROR_ADB_PATH").map { String(cString: $0) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sdcard"), withIntermediateDirectories: true)
        let tool = root.appendingPathComponent("adb")
        // Run only the upload's filesystem commands, inside a temporary phone directory.
        // Recording commands are logged but never passed to a real shell or device.
        let script = #"""
        #!/bin/sh
        set -eu
        cd "$(dirname "$0")"
        printf '%s\n' "$*" >> calls
        [ "$1" = "-s" ] && [ "$2" = "test-phone" ] || exit 3
        shift 2
        case "$1" in
          shell)
            shift
            case "$1" in
              readlink) printf '%s\n' "$3" | tr -d "'" ;;
              "pgrep "*) if [ -f busy ]; then echo running; else echo stopped; fi ;;
              "pkill "*) if [ -e launching ] && [ ! -e launched ]; then touch early-stop; fi ;;
              "settings "*|"find "*|"rm -f "*) exit 0 ;;
              "screenrecord "*) touch launching; sleep 0.2; touch launched; echo started ;;
              "if [ "*|"rm -rf '/sdcard/.phonerelay-upload-"*)
                printf '%s\n' "$*" | sed 's|/sdcard/|./sdcard/|g' | /bin/sh ;;
              *) exit 4 ;;
            esac ;;
          push)
            cp "$2" ".$3"
            if [ -e race ]; then printf existing > "sdcard/$(basename "$2")"; fi ;;
          pull)
            if [ "$2" = "/sdcard/second.mp4" ]; then printf partial > "$3"; exit 1; fi
            cp "fixture.mp4" "$3"
            if [ -e conflict ]; then printf existing > "$(dirname "$(dirname "$3")")/$(basename "$3")"; fi ;;
          *) exit 5 ;;
        esac
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        setenv("ANDROID_MIRROR_ADB_PATH", tool.path, 1)
        guard Tooling.toolPath(named: "adb") == tool.path else { throw XCTSkip("Requires the debug adb override") }
    }

    override func tearDownWithError() throws {
        if let previousADB { setenv("ANDROID_MIRROR_ADB_PATH", previousADB, 1) }
        else { unsetenv("ANDROID_MIRROR_ADB_PATH") }
        try FileManager.default.removeItem(at: root)
    }

    private func read(_ file: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
    }

    private func write(_ file: String, _ value: String = "") throws {
        try value.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }

    func testUploadPreservesSpacesAndRejectsEarlyAndLateCollisions() throws {
        let name = " spaced file "
        let file = root.appendingPathComponent(name)
        func push() -> Bool {
            PhoneFileBrowserService.push(serial: "test-phone", localPath: file.path, remoteDirectory: "/sdcard").succeeded
        }
        try write(name, "original")
        XCTAssertTrue(push())
        XCTAssertEqual(try read("sdcard/" + name), "original")
        try write(name, "replacement")
        XCTAssertFalse(push())
        XCTAssertEqual(try read("sdcard/" + name), "original")
        try FileManager.default.removeItem(at: root.appendingPathComponent("sdcard/" + name))
        try write("race")
        XCTAssertFalse(push())
        XCTAssertEqual(try read("sdcard/" + name), "existing")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("sdcard").path), [name])
    }

    @MainActor
    func testDropAfterDeviceSwitchIsRejected() async {
        let browser = FileBrowserModel(serialProvider: { "other-phone" })
        let drag = PhoneEntryTransfer(serial: "test-phone", remotePath: "/sdcard/item", isDirectory: false)
        let folder = PhoneFileEntry(name: "Download", kind: .directory, modifiedText: "")
        browser.relocate(drag, into: folder, copy: false)
        XCTAssertEqual(browser.errorMessage, "The connected phone changed. Drag the item again.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("calls").path))
    }

    private enum FixtureError: Error { case recordingTimedOut }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw FixtureError.recordingTimedOut
    }

    @MainActor
    func testBusyPhoneKeepsItsExistingRecording() async throws {
        try write("busy")
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        model.selectedDevice.adbSerial = "test-phone"
        model.toggleScreenRecording()
        try await waitUntil { !model.isRecording }
        XCTAssertNotNil(model.activeError)
        let calls = try read("calls")
        XCTAssertTrue(calls.contains("pgrep"))
        XCTAssertFalse(calls.contains("pkill"))
        XCTAssertFalse(calls.contains("shell screenrecord"))
    }

    @MainActor
    func testStopWhileLaunchingStaysOnOriginalPhone() async throws {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        model.selectedDevice.adbSerial = "test-phone"
        model.toggleScreenRecording()
        try await waitUntil { FileManager.default.fileExists(atPath: root.appendingPathComponent("launching").path) }
        let token = model.screenRecordingSessionToken
        model.selectedDevice.adbSerial = "other-phone"
        try write("busy")
        model.toggleScreenRecording()
        try await waitUntil { !model.isFinalizingRecording }
        let calls = try read("calls")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("early-stop").path))
        XCTAssertTrue(calls.contains("-s test-phone shell pkill -2 -f"))
        XCTAssertTrue(calls.contains("phonerelay-record-\(token)-[0-9]+"))
        XCTAssertFalse(calls.contains("other-phone"))
        XCTAssertFalse(calls.contains(" pull "))
        XCTAssertFalse(calls.contains("shell rm -f"))
    }

    @MainActor
    func testFailedSecondPullAndFinalMoveKeepPhoneCopies() async throws {
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else { throw XCTSkip("ffmpeg is required to generate a tiny MP4 fixture") }
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: ffmpeg)
        generator.arguments = ["-loglevel", "error", "-f", "lavfi", "-i", "color=s=32x32:d=0.2",
                               "-c:v", "libx264", root.appendingPathComponent("fixture.mp4").path]
        try generator.run()
        generator.waitUntilExit()
        XCTAssertEqual(generator.terminationStatus, 0)
        let output = root.appendingPathComponent("saved")
        let defaults = UserDefaults.standard
        let key = AppModel.recordingFolderPathDefaultsKey
        let bookmark = AppModel.recordingFolderBookmarkDefaultsKey
        let savedPath = defaults.object(forKey: key)
        let savedBookmark = defaults.object(forKey: bookmark)
        defer {
            defaults.set(savedPath, forKey: key)
            defaults.set(savedBookmark, forKey: bookmark)
        }
        defaults.removeObject(forKey: bookmark)
        defaults.set(output.path, forKey: key)
        for count in [2, 1] {
            let model = AppModel(startBackgroundServices: false, pairedPhones: [])
            model.screenRecordingSessionToken = UUID().uuidString
            model.screenRecordingSerial = "test-phone"
            model.screenRecordingRemotePaths = Array(["/sdcard/first.mp4", "/sdcard/second.mp4"].prefix(count))
            if count == 1 { try write("conflict") }
            model.stopScreenRecordingCleanup()
            try await waitUntil { !model.isFinalizingRecording }
            XCTAssertNotNil(model.activeError)
            XCTAssertNil(model.lastCaptureURL)
            let calls = try read("calls")
            XCTAssertTrue(calls.contains("pull /sdcard/second.mp4"))
            XCTAssertFalse(calls.contains("shell rm -f"))
            let files = try FileManager.default.contentsOfDirectory(atPath: output.path)
            if count == 2 { XCTAssertTrue(files.isEmpty) }
            else {
                XCTAssertEqual(files.count, 1)
                XCTAssertEqual(try read("saved/" + XCTUnwrap(files.first)), "existing")
            }
        }
    }
}
#endif
