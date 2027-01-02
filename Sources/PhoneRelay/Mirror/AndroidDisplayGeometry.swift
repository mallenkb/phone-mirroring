import Foundation

enum AndroidDisplayGeometry {
    /// Feed the bundled reader to a single shell over stdin. The temporary
    /// directory belongs to this invocation, even during rapid reconnections.
    private static let command = """
        exec 2>/dev/null
        [ "$(getprop ro.build.version.sdk)" -ge 31 ] || exit 0
        umask 077
        dir=$(mktemp -d /data/local/tmp/phone-relay-display.XXXXXXXX) || exit 1
        trap 'rm -f "$dir/display.jar"; rmdir "$dir"' EXIT
        cat > "$dir/display.jar" && chmod 400 "$dir/display.jar" || exit 1
        CLASSPATH="$dir/display.jar" app_process / com.mallenkb.phonerelay.DisplayGeometry
        """

    /// Never infer the target from the other devices attached to adb.
    static func read(serial: String) -> MirrorDisplayGeometry? {
        guard !serial.isEmpty, !Logger.isRunningUnderXCTest, !Task.isCancelled,
              let url = Bundle.module.url(forResource: "DisplayGeometry", withExtension: "jar"),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        let result = Tooling.runResult(
            "adb", arguments: ["-s", serial, "shell", "-T", command],
            timeout: 4, standardInput: file
        )
        guard result.succeeded, !Task.isCancelled else { return nil }
        return MirrorDisplayGeometry.parse(result.output)
    }

    enum PreviewKind: String { case image, icon }

    static func preview(_ kind: PreviewKind, value: String, serial: String) -> Data? {
        guard !serial.isEmpty, !value.isEmpty, !value.contains("\0"),
              !Task.isCancelled, !Logger.isRunningUnderXCTest,
              let url = Bundle.module.url(forResource: "DisplayGeometry", withExtension: "jar"),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        let script = """
            exec 2>/dev/null
            [ "$(getprop ro.build.version.sdk)" -ge 28 ] || exit 0
            umask 077
            dir=$(mktemp -d /data/local/tmp/phone-relay-preview.XXXXXXXX) || exit 1
            trap 'rm -f "$dir/preview.jar"; rmdir "$dir"' EXIT
            cat > "$dir/preview.jar" && chmod 400 "$dir/preview.jar" || exit 1
            CLASSPATH="$dir/preview.jar" app_process / com.mallenkb.phonerelay.Preview \(kind.rawValue) \(PhoneFileBrowserService.shellQuoted(value))
            """
        let result = Tooling.runDataResult("adb", arguments: ["-s", serial, "shell", "-T", script],
                                           timeout: 5, standardInput: file)
        guard result.succeeded, result.data.count <= 512 * 1024,
              result.data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return nil }
        return result.data
    }
}
