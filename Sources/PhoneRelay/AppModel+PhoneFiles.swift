import Combine
import Foundation

/// What Phone Files needs to know about which phone is connected.
extension AppModel {
    /// Fires when the connected phone, or what's known about it, changes.
    var phoneChanges: AnyPublisher<Void, Never> {
        let device = $selectedDevice
            .map { [$0.adbSerial ?? "", $0.name, $0.network] }
            .removeDuplicates()
            .map { _ in () }
        let records = $pairedPhones.removeDuplicates().map { _ in () }
        return device.merge(with: records).eraseToAnyPublisher()
    }

    func phoneIdentity(forSerial serial: String) -> String {
        Self.phoneIdentity(forSerial: serial, in: pairedPhones)
    }

    /// The same value for one phone over USB and Wi-Fi. When the saved phones
    /// don't settle it, the serial itself is used, so an unclear case counts
    /// as a different phone.
    nonisolated static func phoneIdentity(
        forSerial serial: String,
        in records: [PairedPhoneRecord]
    ) -> String {
        let matches = records.filter { recordMatchesSelectedADBSerial($0, selectedSerial: serial) }
        guard matches.count == 1, let record = matches.first else { return serial }
        return identitySerials(for: record).first ?? record.id
    }
}
