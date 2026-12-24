import Foundation

/// The name people see for a phone. `displayName` on a saved phone is its model
/// and is used to recognize it, so it's never shown when there's something
/// better and never changed by a rename (INVARIANTS.md rule 27).
extension PairedPhoneRecord {
    /// What the phone is called when the user hasn't renamed it here.
    var defaultTitle: String { phoneName ?? displayName }
    var title: String { customName ?? defaultTitle }
    /// Nil until the phone has a name of its own or one from the user.
    var properName: String? { customName ?? phoneName }
}

@MainActor
extension AppModel {
    /// The name to show for the phone the app is working with, or nil to show
    /// its model.
    var selectedPhoneTitle: String? {
        Self.savedPhone(for: selectedDevice, in: pairedPhones)?.properName
    }

    func phoneTitle(forSerial serial: String) -> String? {
        Self.savedPhone(withSerial: serial, in: pairedPhones)?.properName
    }

    /// Nil when no saved phone, or more than one, has this address.
    nonisolated static func savedPhone(
        withSerial serial: String,
        in records: [PairedPhoneRecord]
    ) -> PairedPhoneRecord? {
        let matches = records.filter { recordMatchesSelectedADBSerial($0, selectedSerial: serial) }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Two phones can be the same model, so the model only decides when it
    /// leaves one candidate.
    nonisolated static func savedPhone(
        for device: MirrorDevice,
        in records: [PairedPhoneRecord]
    ) -> PairedPhoneRecord? {
        if let serial = device.adbSerial, let live = savedPhone(withSerial: serial, in: records) {
            return live
        }
        if let exact = records.first(where: { $0.id == device.id }) { return exact }
        let sameModel = records.filter {
            PairedPhoneStore.isSpecificDeviceName($0.displayName)
                && PairedPhoneStore.normalizedDeviceName($0.displayName)
                    == PairedPhoneStore.normalizedDeviceName(device.name)
        }
        return sameModel.count == 1 ? sameModel[0] : nil
    }

    /// Renames a phone in Phone Relay only. An empty name goes back to the
    /// phone's own.
    func renamePhone(id: PairedPhoneRecord.ID, to newName: String) {
        updatePhone(id: id) { record in
            let name = Self.cleanPhoneName(newName)
            record.customName = name == record.defaultTitle ? nil : name
        }
    }

    /// Reads the name set on the phone. Called once a mirror is showing, so it
    /// never delays the first picture.
    func refreshPhoneName(serial: String?) {
        guard let serial = serial ?? selectedDevice.adbSerial else { return }
        Task { [weak self] in
            let result = await Task.detached {
                Tooling.runResult(
                    "adb",
                    arguments: ["-s", serial, "shell", Self.phoneNameCommand],
                    timeout: 4
                )
            }.value
            guard let self, result.succeeded else { return }
            guard let record = Self.savedPhone(withSerial: serial, in: self.pairedPhones),
                  let name = Self.phoneName(in: result.output, model: record.displayName) else { return }
            self.updatePhone(id: record.id) { $0.phoneName = name }
        }
    }

    /// The name in the phone's own settings, then the retail names some makers
    /// store on the phone.
    nonisolated static let phoneNameCommand = [
        "settings get global device_name",
        "getprop ro.product.marketname",
        "getprop ro.config.marketing_name",
        "getprop ro.vendor.oplus.market.name"
    ].map { $0 + " 2>/dev/null" }.joined(separator: "; ")

    nonisolated static func phoneName(in output: String, model: String) -> String? {
        func comparable(_ name: String) -> String {
            PairedPhoneStore.normalizedDeviceName(name.replacingOccurrences(of: "-", with: " "))
        }
        return output.split(whereSeparator: \.isNewline)
            .compactMap { cleanPhoneName(String($0)) }
            .first { name in
                name != "null"
                    && comparable(name) != comparable(model)
                    && !name.localizedCaseInsensitiveContains("exception")
                    && !name.lowercased().hasPrefix("cmd:")
            }
    }

    nonisolated static func cleanPhoneName(_ raw: String) -> String? {
        let name = raw
            .components(separatedBy: .controlCharacters).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return name.isEmpty ? nil : String(name.prefix(60))
    }

    private func updatePhone(id: PairedPhoneRecord.ID, _ change: (inout PairedPhoneRecord) -> Void) {
        guard let index = pairedPhones.firstIndex(where: { $0.id == id }) else { return }
        var record = pairedPhones[index]
        change(&record)
        guard record != pairedPhones[index] else { return }
        pairedPhones[index] = record
        store.save(pairedPhones)
    }
}
