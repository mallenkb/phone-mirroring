import AppKit
import Darwin
import Foundation

/// Tells whether the adb server on Phone Relay's private port was started by
/// Phone Relay.
///
/// macOS decides an adb server's Local Network access from the app that started
/// it. A server started by a shell or an AI assistant while Phone Relay was
/// closed answers normally but fails every Wi-Fi connect with "No route to
/// host" (INVARIANTS.md rule 8). Phone Relay marks the environment of every adb
/// process it launches. A server without that mark belongs to something else.
enum ADBServerOwner {
    static let markerName = "PHONE_RELAY_ADB_OWNER"

    enum Verdict: Equatable {
        case phoneRelay
        case other
        /// Not an adb server on our port, or its environment is unreadable.
        case unknown
    }

    struct ProcessDetails: Equatable {
        var arguments: [String]
        var hasEnvironment: Bool
        var marked: Bool
    }

    static func verdict(for process: ProcessDetails, port: String = Tooling.privateADBServerPort) -> Verdict {
        guard process.arguments.contains(where: { $0 == "fork-server" || $0 == "server" }),
              process.arguments.contains(where: { $0.hasPrefix("tcp:") && $0.hasSuffix(":\(port)") }),
              process.hasEnvironment
        else { return .unknown }
        return process.marked ? .phoneRelay : .other
    }

    /// Query only listeners on the private port. Don't read process arguments
    /// or environments from other ADB servers or their clients.
    static func replaceableServerPID() -> pid_t? {
        let result = Tooling.runResult(
            "lsof",
            arguments: ["-nP", "-a", "-c", "adb", "-iTCP:\(Tooling.privateADBServerPort)", "-sTCP:LISTEN", "-Fpc"],
            timeout: 1
        )
        guard result.succeeded,
              let pid = listenerPID(in: result.output),
              let process = details(of: pid), verdict(for: process) == .other,
              !isAnotherPhoneRelayRunning() else { return nil }
        return pid
    }

    static func listenerPID(in output: String) -> pid_t? {
        let fields = output.split(whereSeparator: \.isNewline)
        guard fields.count == 2, fields[0].first == "p", fields[1] == "cadb",
              let pid = pid_t(fields[0].dropFirst()), pid > 0 else { return nil }
        return pid
    }

    static func isAnotherPhoneRelayRunning() -> Bool {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.contains { app in
            app.processIdentifier != ownPID && !app.isTerminated && isPhoneRelay(
                bundleID: app.bundleIdentifier,
                executableName: app.executableURL?.lastPathComponent
            )
        }
    }

    static func isPhoneRelay(bundleID: String?, executableName: String?) -> Bool {
        if let bundleID, bundleID.hasPrefix("com.mallenkb.PhoneRelay") { return true }
        return executableName.map(AppDelegate.phoneRelayExecutableNames.contains) ?? false
    }

    static func details(of pid: pid_t) -> ProcessDetails? {
        var request: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&request, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&request, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parse(Array(buffer.prefix(size)))
    }

    /// Kernel layout: argument count, executable path, padding, the arguments,
    /// then the environment, each ended by a zero byte.
    static func parse(_ bytes: [UInt8]) -> ProcessDetails? {
        let countSize = MemoryLayout<Int32>.size
        guard bytes.count > countSize else { return nil }
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard count >= 0,
              let pathEnd = bytes[countSize...].firstIndex(of: 0),
              let start = bytes[pathEnd...].firstIndex(where: { $0 != 0 })
        else { return nil }
        let fields = bytes[start...].split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count >= count else { return nil }
        let environment = fields.dropFirst(count).prefix { !$0.isEmpty }
        let marker = "\(markerName)=1".utf8
        // Do not decode, retain or log arbitrary environment values.
        return ProcessDetails(
            arguments: fields.prefix(count).map { String(decoding: $0, as: UTF8.self) },
            hasEnvironment: !environment.isEmpty,
            marked: environment.contains { $0.elementsEqual(marker) }
        )
    }
}
