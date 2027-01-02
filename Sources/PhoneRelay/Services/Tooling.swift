import Foundation
import Darwin
import os

/// Discovery + execution of bundled or Homebrew CLI tools.
enum Tooling {
    /// Keep Phone Relay's adb daemon separate from the shell and Android Studio.
    /// The daemon inherits macOS Local Network attribution from its launcher, so
    /// sharing port 5037 lets an unrelated process poison every Wi-Fi connect.
    static let privateADBServerPort = "5038"

    private static let processOutputQueue = DispatchQueue(
        label: "phonerelay.tooling.process-output",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func processEnvironment(for toolName: String) -> [String: String]? {
        guard toolName == "adb" else { return nil }
        var environment = ProcessInfo.processInfo.environment
        // Inherited socket overrides would direct a restart at a different
        // server than the private listener whose ownership we just checked.
        environment.removeValue(forKey: "ADB_SERVER_SOCKET")
        environment.removeValue(forKey: "ANDROID_ADB_SERVER_ADDRESS")
        environment["ANDROID_ADB_SERVER_PORT"] = privateADBServerPort
        // A server keeps the environment it started with, so this shows later
        // whether Phone Relay started it.
        environment[ADBServerOwner.markerName] = "1"
        // Use adb's native macOS USB backend. The libusb backend resets the
        // phone's USB device when it claims it; a Galaxy S22 then re-enumerates,
        // the first read fails, and the server drops the transport and never
        // picks it up again until the cable is replugged (observed 2026-10-04:
        // cable in, macOS sees the phone, `adb devices` shows only Wi-Fi). Only
        // a newly started daemon reads this.
        if environment["ADB_LIBUSB"] == nil {
            environment["ADB_LIBUSB"] = "0"
        }
        return environment
    }

    static func toolPath(named name: String) -> String? {
#if DEBUG
        if name == "adb",
           let rawOverridePath = getenv("ANDROID_MIRROR_ADB_PATH") {
            let overridePath = String(cString: rawOverridePath)
            let url = URL(fileURLWithPath: overridePath).standardizedFileURL
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
               !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: url.path) {
                return url.path
            }
        }
#endif

        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("bin/\(name)").path(percentEncoded: false),
            Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(name)").path(percentEncoded: false),
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
            // System network tools (e.g. `arp`) live here, not in /usr/bin.
            "/usr/sbin/\(name)",
            "/sbin/\(name)"
        ].compactMap { $0 }

        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Path to the `scrcpy-server` dex/jar shipped in the app bundle. The
    /// in-process renderer pushes this to the phone via `adb push`.
    static func scrcpyServerPath() -> String? {
        if let bundledResourcePath = Bundle.main.resourceURL?
            .appendingPathComponent("scrcpy-server")
            .path(percentEncoded: false),
           FileManager.default.fileExists(atPath: bundledResourcePath) {
            return bundledResourcePath
        }

        let bundledMacOSPath = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/scrcpy-server")
            .path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: bundledMacOSPath) {
            return bundledMacOSPath
        }

        if let url = Bundle.module.url(forResource: "scrcpy-server", withExtension: nil),
           FileManager.default.fileExists(atPath: url.path) {
            return url.path
        }
#if DEBUG
        // Fallback for `swift run` and unit tests — walk up to the repo root.
        var url = Bundle.main.bundleURL
        for _ in 0..<8 {
            let candidates = [
                url.appendingPathComponent("Sources/PhoneRelay/Resources/scrcpy-server"),
                url.appendingPathComponent("scrcpy-source/build-mac/server/scrcpy-server")
            ]
            for candidate in candidates {
                let path = candidate.path(percentEncoded: false)
                if FileManager.default.fileExists(atPath: path) {
                    return path
                }
            }
            url = url.deletingLastPathComponent()
            if url.path == "/" { break }
        }
#endif
        return nil
    }

    /// Outcome of running a CLI tool. `succeeded` lets callers branch on the
    /// real process exit status instead of string-matching stdout, which is
    /// brittle against localized output and benign "error" substrings.
    struct RunResult: Sendable {
        var output: String
        var exitCode: Int32
        var timedOut: Bool
        var launched: Bool
        var succeeded: Bool { launched && !timedOut && exitCode == 0 }
    }

    /// Lock-protected storage shared by pipe drain tasks. The lock keeps the
    /// inherited-descriptor timeout path safe even if a reader finishes late.
    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func store(_ value: Data) {
            lock.withLock { data = value }
        }

        func snapshot() -> Data {
            lock.withLock { data }
        }
    }

    private static func readAvailableData(from handle: FileHandle) -> Data {
        var captured = Data()
        while true {
            do {
                let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
                guard !chunk.isEmpty else { return captured }
                captured.append(chunk)
            } catch {
                return captured
            }
        }
    }

    /// Give normal pipe readers a brief chance to observe EOF. If a spawned
    /// descendant inherited a pipe and kept it open, close our read handles so
    /// the command result cannot hang forever. DataBox makes a late drain safe.
    private static func finishDraining(
        _ group: DispatchGroup,
        handles: [FileHandle],
        grace: TimeInterval = 1
    ) {
        guard group.wait(timeout: .now() + grace) == .timedOut else { return }
        handles.forEach { try? $0.close() }
        _ = group.wait(timeout: .now() + grace)
    }

    /// Runs a tool, draining stdout+stderr on a background queue (so a child
    /// that writes more than the pipe buffer can't deadlock against us while we
    /// wait for it to exit) and enforcing a hard timeout. Returns the captured
    /// output plus the real termination status.
    static func runResult(
        _ name: String,
        arguments: [String],
        timeout overrideTimeout: TimeInterval? = nil,
        standardInput: FileHandle? = nil
    ) -> RunResult {
        if name == "adb" { ADBController.prepareDirectToolingCommand(arguments) }
        guard let path = toolPath(named: name) else {
            return RunResult(
                output: "\(name) is missing. Install or bundle \(name).",
                exitCode: -1, timedOut: false, launched: false
            )
        }

        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = processEnvironment(for: name)
        if let standardInput { process.standardInput = standardInput }
        process.standardOutput = pipe
        process.standardError = pipe

        let handle = pipe.fileHandleForReading
        let box = DataBox()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        processOutputQueue.async {
            box.store(readAvailableData(from: handle))
            drainGroup.leave()
        }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            handle.closeFile()
            finishDraining(drainGroup, handles: [handle])
            return RunResult(
                output: "Failed to run \(name): \(error.localizedDescription)",
                exitCode: -1, timedOut: false, launched: false
            )
        }

        let timeout: TimeInterval = overrideTimeout ?? (name == "adb" ? 5 : 30)
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut && process.isRunning {
            timedOut = true
            process.terminate()
            Thread.sleep(forTimeInterval: 0.1)
            if process.isRunning { process.interrupt() }
            Thread.sleep(forTimeInterval: 0.1)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }

        process.waitUntilExit()
        finishDraining(drainGroup, handles: [handle])
        let output = String(data: box.snapshot(), encoding: .utf8) ?? ""
        return RunResult(
            output: output,
            exitCode: process.terminationStatus,
            timedOut: timedOut,
            launched: true
        )
    }

    /// Outcome of `runDataResult` — raw stdout bytes instead of merged text.
    struct DataRunResult {
        var data: Data
        var exitCode: Int32
        var timedOut: Bool
        var launched: Bool
        var succeeded: Bool { launched && !timedOut && exitCode == 0 }
    }

    /// Like `runResult`, but keeps stdout as raw bytes and drains stderr on a
    /// separate pipe so binary output (e.g. `adb exec-out screencap -p`) can't
    /// be corrupted by interleaved stderr text. Same hard timeout and
    /// terminate → interrupt → SIGKILL escalation as `runResult`.
    static func runDataResult(
        _ name: String,
        arguments: [String],
        timeout overrideTimeout: TimeInterval? = nil,
        standardInput: FileHandle? = nil
    ) -> DataRunResult {
        if name == "adb" { ADBController.prepareDirectToolingCommand(arguments) }
        guard let path = toolPath(named: name) else {
            return DataRunResult(data: Data(), exitCode: -1, timedOut: false, launched: false)
        }

        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = processEnvironment(for: name)
        if let standardInput { process.standardInput = standardInput }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let box = DataBox()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        processOutputQueue.async {
            box.store(readAvailableData(from: stdoutHandle))
            drainGroup.leave()
        }
        // stderr must be drained too, or a chatty child deadlocks on a full pipe.
        drainGroup.enter()
        processOutputQueue.async {
            _ = readAvailableData(from: stderrHandle)
            drainGroup.leave()
        }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            stdoutHandle.closeFile()
            stderrHandle.closeFile()
            finishDraining(drainGroup, handles: [stdoutHandle, stderrHandle])
            return DataRunResult(data: Data(), exitCode: -1, timedOut: false, launched: false)
        }

        let timeout: TimeInterval = overrideTimeout ?? (name == "adb" ? 5 : 30)
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut && process.isRunning {
            timedOut = true
            process.terminate()
            Thread.sleep(forTimeInterval: 0.1)
            if process.isRunning { process.interrupt() }
            Thread.sleep(forTimeInterval: 0.1)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }

        process.waitUntilExit()
        finishDraining(drainGroup, handles: [stdoutHandle, stderrHandle])
        return DataRunResult(
            data: box.snapshot(),
            exitCode: process.terminationStatus,
            timedOut: timedOut,
            launched: true
        )
    }

    static func run(_ name: String, arguments: [String], timeout overrideTimeout: TimeInterval? = nil) -> String {
        let result = runResult(name, arguments: arguments, timeout: overrideTimeout)
        if result.timedOut {
            let timeout: TimeInterval = overrideTimeout ?? (name == "adb" ? 5 : 30)
            // Callers log this string. Arguments can include pairing codes and message text.
            return "\(name) timed out after \(Int(timeout))s"
        }
        return result.output
    }
}

enum Logger {
    struct Field: Sendable {
        enum Privacy: Sendable {
            case publicValue
            case privateValue
        }

        let key: String
        let value: String
        let privacy: Privacy

        static func publicValue(_ key: String, _ value: String) -> Field {
            Field(key: key, value: value, privacy: .publicValue)
        }

        static func privateValue(_ key: String, _ value: String) -> Field {
            Field(key: key, value: value, privacy: .privateValue)
        }
    }

    /// Unified-logging handle — visible in Console.app, filterable by subsystem.
    private static let osLog = os.Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.example.PhoneRelay",
        category: "app"
    )
    /// Hard cap on the on-disk log; trimmed to the most recent half when hit so
    /// it can never grow unbounded.
    private static let maxLogBytes: UInt64 = 2 * 1024 * 1024
    private static let queue = DispatchQueue(label: "phonerelay.logger")
    private static let timestampFormatter = ISO8601DateFormatter()
    /// True when hosted by XCTest. File logging is then redirected to a temp
    /// file so the suite never appends fixture data to the shipping app's
    /// `~/Library/Logs/PhoneRelay.log` (which made live debugging confusing).
    static let isRunningUnderXCTest: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()
    static let logURL: URL = {
        if isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("PhoneRelay-xctest.log")
        }
        return URL(
            fileURLWithPath: NSString(string: "~/Library/Logs/PhoneRelay.log").expandingTildeInPath
        )
    }()

    /// File only. Never forward these entries to unified logging or analytics.
    static func local(_ message: String) {
        let line = singleLine(message)
        queue.async { appendToFile(DiagnosticsBundleService.redact(line)) }
    }

    static func log(_ message: String) {
        // Apply the format-independent baseline at ingestion too. Bundle
        // export performs another pass with paired-device identities, but IPs,
        // endpoints, notification fields, and labelled serials should never be
        // persisted in the first place.
        let redactedMessage = DiagnosticsBundleService.redact(singleLine(message))
        osLog.log("\(redactedMessage, privacy: .public)")
        queue.async { appendToFile(redactedMessage) }
    }

    /// Records an event as key/value fields while dropping private values at
    /// the logging boundary. This keeps identifiers out of both Console.app
    /// and the plaintext rolling log, rather than relying only on later bundle
    /// redaction to catch every sensitive value format.
    static func log(_ event: String, fields: [Field]) {
        let renderedFields = fields.map { field in
            let key = singleLine(field.key)
            switch field.privacy {
            case .publicValue:
                return "\(key)=\(singleLine(field.value))"
            case .privateValue:
                return "\(key)=«private»"
            }
        }
        let message = ([singleLine(event)] + renderedFields).joined(separator: " ")
        osLog.log("\(message, privacy: .public)")
        queue.async { appendToFile(message) }
    }

    /// Block until every queued `log` write has hit disk. Test-only helper so a
    /// test can assert on the on-disk log right after calling `log`.
    static func flushForTesting() { flush() }

    /// Drain pending file writes before a normal exit.
    static func flush() {
        queue.sync {}
    }

    private static func singleLine(_ value: String) -> String {
        value.replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
    }

    /// Also tighten logs created by older builds. Avoid following links or
    /// changing permissions on a different user's file.
    private static func openPrivateLog() -> FileHandle? {
        let fd = Darwin.open(logURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              (info.st_mode & S_IFMT) == S_IFREG,
              (info.st_mode & 0o777) == 0o600 || fchmod(fd, 0o600) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func prepareLogForViewing() -> Bool {
        queue.sync {
            guard let handle = openPrivateLog() else { return false }
            try? handle.close()
            return true
        }
    }

    /// Read between writes so the export includes the latest event and can
    /// never catch the file halfway through rotation.
    static func logSnapshot() -> String? {
        queue.sync {
            guard let handle = openPrivateLog() else { return nil }
            defer { try? handle.close() }
            return String(data: handle.readDataToEndOfFile(), encoding: .utf8)
        }
    }

    private static func appendToFile(_ message: String) {
        let line = "[\(timestampFormatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        guard let handle = openPrivateLog() else { return }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(data)
        if handle.offsetInFile > maxLogBytes {
            handle.seek(toFileOffset: handle.offsetInFile - maxLogBytes / 2)
            var tail = handle.readDataToEndOfFile()
            // Drop the partial first line so the trimmed log starts on a clean
            // boundary instead of mid-line (or mid-UTF-8-codepoint).
            if let newline = tail.firstIndex(of: 0x0A) {
                tail = tail.subdata(in: tail.index(after: newline)..<tail.endIndex)
            }
            handle.truncateFile(atOffset: 0)
            handle.seek(toFileOffset: 0)
            handle.write(tail)
        }
    }
}
