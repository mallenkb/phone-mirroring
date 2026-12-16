import Foundation

/// State of Phone Relay Helper on the connected phone.
enum HelperAppStatus: Equatable, Sendable {
    /// No phone checked yet this session.
    case unknown
    case notInstalled
    case installing
    /// Installed but missing WRITE_SECURE_SETTINGS (granting is automatic
    /// while a phone is connected).
    case needsPermission
    case ready
    case failed(String)

    var summary: String {
        switch self {
        case .unknown: return "Connect your phone to check"
        case .notInstalled: return "Not installed"
        case .installing: return "Installing…"
        case .needsPermission: return "Installed, finishing setup…"
        case .ready: return "Installed and active"
        case .failed(let reason): return "Couldn't install: \(reason)"
        }
    }
}

/// Phone Relay Helper (AndroidHelper/) turns Wireless debugging back on after a
/// phone reboot or Wi-Fi rejoin, so the phone reconnects without a cable. It is
/// optional: the user opts in during onboarding or in Settings, and the app
/// then installs the bundled APK the next time a phone is connected. It needs
/// WRITE_SECURE_SETTINGS, which only adb can grant, so the app grants it too.
extension AppModel {
    nonisolated static let helperPackageName = "com.mallenkb.phonerelay.helper"
    nonisolated static let writeSecureSettingsPermission = "android.permission.WRITE_SECURE_SETTINGS"
    nonisolated static let installsHelperWhenPhoneConnectsDefaultsKey = "Helper.installWhenPhoneConnects"

    nonisolated static var bundledHelperAPKURL: URL? {
        Bundle.module.url(forResource: "PhoneRelayHelper", withExtension: "apk")
    }

    /// `pm list packages <name>` prints `package:<name>` per match.
    nonisolated static func isHelperInstalled(packageListOutput: String) -> Bool {
        packageListOutput
            .split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces) == "package:\(helperPackageName)" }
    }

    /// `dumpsys package` lists development grants as
    /// `android.permission.X: granted=true`.
    nonisolated static func isHelperPermissionGranted(dumpsysPackageOutput: String) -> Bool {
        dumpsysPackageOutput
            .split(whereSeparator: \.isNewline)
            .contains { $0.contains("\(writeSecureSettingsPermission): granted=true") }
    }

    /// `adb install` prints "Success" on its last line when it worked.
    nonisolated static func adbInstallSucceeded(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces) == "Success" }
    }

    /// The connected phone to install on: USB first, then Wi-Fi.
    var helperTargetSerial: String? {
        latestAuthorizedADBDevices.first(where: \.isUSB)?.serial
            ?? latestAuthorizedADBDevices.first?.serial
    }

    /// Checks a newly connected phone once per session: grants the permission
    /// if the helper is installed, and installs it if the user opted in.
    func checkHelperAppIfNeeded(serial: String) {
        guard backgroundServicesEnabled,
              !connectionCoordinator.helperPermissionCheckedSerials.contains(serial)
        else { return }
        runHelperSetup(serial: serial)
    }

    /// "Install now" in Settings: opts in and installs on the connected phone.
    func installHelperAppNow() {
        installsHelperWhenPhoneConnects = true
        guard let serial = helperTargetSerial else {
            helperAppStatus = .unknown
            return
        }
        connectionCoordinator.helperPermissionCheckedSerials.remove(serial)
        runHelperSetup(serial: serial)
    }

    private func updateHelperStatus(_ status: HelperAppStatus, serial: String) {
        guard helperTargetSerial == serial else { return }
        helperAppStatus = status
    }

    typealias HelperCommand = @Sendable ([String], TimeInterval) -> Tooling.RunResult

    private func runHelperSetup(serial: String) {
        runHelperSetup(serial: serial, command: { [adb] in adb.runResult($0, timeout: $1) })
    }

    func runHelperSetup(serial: String, command: @escaping HelperCommand) {
        guard connectionCoordinator.helperSetupTask == nil else { return }
        // A busy worker hasn't checked the other phones in this refresh.
        connectionCoordinator.helperPermissionCheckedSerials.insert(serial)
        let apk = Self.bundledHelperAPKURL
        connectionCoordinator.helperSetupTask = Task { [weak self] in
            defer {
                self?.connectionCoordinator.helperSetupTask = nil
                if Task.isCancelled {
                    self?.connectionCoordinator.helperPermissionCheckedSerials.remove(serial)
                    self?.updateHelperStatus(.unknown, serial: serial)
                } else if let self, let next = self.latestAuthorizedADBDevices.first(where: {
                    !self.connectionCoordinator.helperPermissionCheckedSerials.contains($0.serial)
                }) {
                    self.runHelperSetup(serial: next.serial, command: command)
                }
            }
            guard !Task.isCancelled else { return }
            let packages = await Task.detached(priority: .utility) {
                command(
                    ["-s", serial, "shell", "pm", "list", "packages", Self.helperPackageName],
                    4
                )
            }.value
            guard let self, !Task.isCancelled else { return }
            guard packages.succeeded else {
                self.updateHelperStatus(.failed("Android did not return the package list"), serial: serial)
                return
            }

            if !Self.isHelperInstalled(packageListOutput: packages.output) {
                guard self.installsHelperWhenPhoneConnects else {
                    self.updateHelperStatus(.notInstalled, serial: serial)
                    return
                }
                guard let apk else {
                    self.updateHelperStatus(.failed("the helper isn't bundled with this build"), serial: serial)
                    return
                }
                self.updateHelperStatus(.installing, serial: serial)
                let output = await Task.detached(priority: .utility) {
                    command(["-s", serial, "install", "-r", apk.path], 60).output
                }.value
                guard !Task.isCancelled else { return }
                guard Self.adbInstallSucceeded(output) else {
                    let reason = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? "unknown error"
                    Logger.log("Phone Relay Helper install failed", fields: [
                        .privateValue("serial", serial), .privateValue("reason", reason)
                    ])
                    self.updateHelperStatus(.failed(reason), serial: serial)
                    return
                }
                Logger.log("Phone Relay Helper installed", fields: [.privateValue("serial", serial)])
            }

            self.updateHelperStatus(.needsPermission, serial: serial)
            var granted = await Task.detached(priority: .utility) {
                let dump = command(["-s", serial, "shell", "dumpsys", "package", Self.helperPackageName], 6).output
                return Self.isHelperPermissionGranted(dumpsysPackageOutput: dump)
            }.value
            guard !Task.isCancelled else { return }
            if !granted {
                granted = await Task.detached(priority: .utility) {
                    let result = command(
                        ["-s", serial, "shell", "pm", "grant", Self.helperPackageName, Self.writeSecureSettingsPermission],
                        6
                    )
                    Logger.log("Phone Relay Helper permission grant", fields: [
                        .privateValue("serial", serial),
                        .publicValue("granted", String(result.succeeded))
                    ])
                    return result.succeeded
                }.value
                guard !Task.isCancelled else { return }
            }
            if granted {
                // Start it once so it registers its Wi-Fi callback and turns
                // Wireless debugging on now, not only after the next reboot.
                // The ordered broadcast waits for the receiver's 2s and 8s delays.
                let started = await Task.detached(priority: .utility) {
                    command(["-s", serial, "shell", "am", "broadcast", "-n", "\(Self.helperPackageName)/.BootReceiver"], 15).succeeded
                }.value
                guard !Task.isCancelled else { return }
                self.updateHelperStatus(started ? .ready : .failed("Android did not confirm helper startup"), serial: serial)
            } else {
                self.updateHelperStatus(.failed("Android refused the permission"), serial: serial)
            }
        }
    }
}
