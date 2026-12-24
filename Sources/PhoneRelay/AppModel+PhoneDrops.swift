import AppKit
import Foundation

/// Things dropped onto the mirror, and the short notices shown over it.
extension AppModel {
    enum TransferActivityPhase: Equatable {
        case installing
        case copying
        case completed
        case failed
        case keptPrivate
        case skipped
        case safeToUnplug
    }

    struct TransferActivity: Equatable, Identifiable {
        let id = UUID()
        var phase: TransferActivityPhase
        var title: String
        var detail: String

        var isInProgress: Bool {
            phase == .installing || phase == .copying
        }

        var symbolName: String {
            switch phase {
            case .installing: return "square.and.arrow.down.fill"
            case .copying: return "arrow.down.doc.fill"
            case .completed: return "checkmark.circle.fill"
            case .failed: return "exclamationmark.triangle.fill"
            case .keptPrivate: return "lock.fill"
            case .skipped: return "exclamationmark.triangle.fill"
            case .safeToUnplug: return "cable.connector.slash"
            }
        }

        /// Longer when the user may be looking at the phone or has to act.
        var secondsOnScreen: TimeInterval {
            phase == .safeToUnplug || phase == .skipped ? 4 : 1.6
        }
    }

    /// Handles files dropped onto the mirror: `.apk`s are installed, everything
    /// else is copied to the phone's Download folder. A file whose name is
    /// already taken there is skipped, never replaced.
    func handleDroppedFiles(_ urls: [URL]) {
        let fileURLs = urls.filter { $0.isFileURL }
        guard !fileURLs.isEmpty else { return }
        guard dragAndDropFileTransferEnabled else {
            reportError("File transfer disabled", "Turn on drag-and-drop file transfer in Settings to send files to the phone.")
            return
        }
        guard let serial = selectedDevice.adbSerial else {
            reportError("Can’t send files", "Connect a device before dropping files onto the mirror.")
            return
        }
        Task { [weak self] in
            var installed = 0
            var pushed = 0
            var skipped: [String] = []
            var failure: String?
            for (index, url) in fileURLs.enumerated() where failure == nil {
                let isAPK = url.pathExtension.lowercased() == "apk"
                self?.transferActivity = Self.transferActivity(
                    for: url,
                    isAPK: isAPK,
                    index: index,
                    total: fileURLs.count
                )
                guard isAPK else {
                    let outcome = await Task.detached {
                        PhoneFileBrowserService.push(
                            serial: serial, localPath: url.path, remoteDirectory: Self.dropDirectory
                        )
                    }.value
                    if outcome.succeeded {
                        pushed += 1
                    } else if outcome.isNameTaken {
                        skipped.append(url.lastPathComponent)
                    } else {
                        failure = outcome.message
                    }
                    continue
                }
                let args = Self.adbDeviceArguments(serial: serial) + ["install", "-r", url.path]
                let result = await Task.detached {
                    Tooling.runResult("adb", arguments: args, timeout: 300)
                }.value
                if result.output.localizedCaseInsensitiveContains("success") {
                    installed += 1
                } else {
                    failure = Self.oneLine(result.output)
                }
            }
            if pushed > 0 {
                Task.detached {
                    PhoneFileBrowserService.requestMediaScan(serial: serial, remotePath: Self.dropDirectory)
                }
            }
            guard let self else { return }
            if let failure {
                self.present(TransferActivity(
                    phase: .failed,
                    title: "Transfer failed",
                    detail: failure
                ))
                self.reportError("Transfer failed", "Couldn’t send a file to the phone: \(failure)")
            } else {
                var parts: [String] = []
                if installed > 0 { parts.append("Installed \(installed) app\(installed == 1 ? "" : "s")") }
                if pushed > 0 { parts.append("Copied \(pushed) file\(pushed == 1 ? "" : "s") to Download") }
                let summary = parts.joined(separator: " · ")
                let notice = Self.transferSummary(sent: summary, skipped: skipped)
                self.present(notice)
                Logger.log("Dropped files: \(summary) skipped=\(skipped.count)")
                self.notify(
                    title: summary.isEmpty ? notice.title : "Sent to phone",
                    body: [summary, notice.detail].filter { !$0.isEmpty }.joined(separator: ". ")
                )
            }
        }
    }

    nonisolated static let dropDirectory = "/sdcard/Download"

    /// What to say once a drop has finished without an error.
    nonisolated static func transferSummary(sent: String, skipped: [String]) -> TransferActivity {
        guard let first = skipped.first else {
            return TransferActivity(phase: .completed, title: sent, detail: "")
        }
        let isOne = skipped.count == 1
        guard sent.isEmpty else {
            return TransferActivity(
                phase: .skipped,
                title: sent,
                detail: "Skipped \(isOne ? first : "\(skipped.count) files"), already in Downloads"
            )
        }
        return TransferActivity(
            phase: .skipped,
            title: isOne ? "Already in Downloads" : "\(skipped.count) files already in Downloads",
            detail: isOne ? "Rename \(first) to send it" : "Rename them to send them"
        )
    }

    private nonisolated static func transferActivity(
        for url: URL,
        isAPK: Bool,
        index: Int,
        total: Int
    ) -> TransferActivity {
        let fileName = url.lastPathComponent
        let detail = total <= 1 ? fileName : "\(index + 1) of \(total) · \(fileName)"
        return TransferActivity(
            phase: isAPK ? .installing : .copying,
            title: isAPK ? "Installing APK" : "Copying file",
            detail: detail
        )
    }

    // MARK: - Links

    /// Opens a dropped link in the phone's own browser or matching app.
    func openLinkOnPhone(_ url: URL) {
        guard let serial = selectedDevice.adbSerial else {
            reportError("Can’t open the link", "Connect a phone before dropping a link onto the mirror.")
            return
        }
        let arguments = Self.adbDeviceArguments(serial: serial) + ["shell", Self.openLinkCommand(for: url)]
        Task { [weak self] in
            let result = await Task.detached {
                Tooling.runResult("adb", arguments: arguments, timeout: 15)
            }.value
            guard let self else { return }
            // `am` exits 0 even when nothing on the phone could open the link.
            guard result.succeeded, !Self.reportsActivityError(result.output) else {
                self.reportError("Couldn’t open the link", "The phone didn’t open it. Unlock the phone and drop the link again.")
                return
            }
            self.showNotice(TransferActivity(
                phase: .completed,
                title: "Opened on phone",
                detail: url.host ?? ""
            ))
        }
    }

    nonisolated static func openLinkCommand(for url: URL) -> String {
        "am start -a android.intent.action.VIEW -c android.intent.category.BROWSABLE -d "
            + PhoneFileBrowserService.shellQuoted(url.absoluteString)
    }

    nonisolated static func reportsActivityError(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("Error")
        }
    }

    // MARK: - Notices

    func showPasswordNotSharedNotice() {
        showNotice(TransferActivity(
            phase: .keptPrivate,
            title: "Password not shared",
            detail: "It stayed on your Mac."
        ))
    }

    /// Says the cable can come out, once per plug-in, when a Wi-Fi mirror has
    /// kept running with the same phone still plugged in. Some phones show one
    /// picture and then fail, and adb can take a few seconds to list the cable
    /// again after a switch, so wait and look more than once.
    func showUnplugNoticeOnceSteady(session: MirrorSession, serial: String?) {
        guard let serial, Self.isWirelessADBTarget(serial) else { return }
        Task { [weak self, weak session] in
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, let session, self.mirrorSession === session else { return }
                if self.showUnplugNoticeIfPluggedIn(mirrorSerial: serial) { return }
            }
        }
    }

    /// Returns true once there is nothing left to say about this cable.
    @discardableResult
    func showUnplugNoticeIfPluggedIn(mirrorSerial: String) -> Bool {
        let phone = phoneIdentity(forSerial: mirrorSerial)
        guard let cable = latestAuthorizedADBDevices.first(where: {
            $0.isUSB && phoneIdentity(forSerial: $0.serial) == phone
        })?.serial else { return false }
        guard !unplugNoticeShownSerials.contains(cable) else { return true }
        // Files may still be copying over the cable.
        guard transferActivity?.isInProgress != true else { return false }
        unplugNoticeShownSerials.insert(cable)
        showNotice(TransferActivity(
            phase: .safeToUnplug,
            title: "You can unplug now",
            detail: "Connected over Wi-Fi."
        ))
        return true
    }

    /// Shows a notice over the mirror, then forgets it so the next mirror
    /// window doesn't open with an old one. A running transfer keeps its place.
    private func showNotice(_ notice: TransferActivity) {
        guard transferActivity?.isInProgress != true else { return }
        present(notice)
    }

    private func present(_ notice: TransferActivity) {
        transferActivity = notice
        Task { [weak self] in
            // Leave time for the notice to fade out by itself.
            try? await Task.sleep(nanoseconds: UInt64((notice.secondsOnScreen + 0.9) * 1_000_000_000))
            guard let self, self.transferActivity?.id == notice.id else { return }
            self.transferActivity = nil
        }
    }
}
