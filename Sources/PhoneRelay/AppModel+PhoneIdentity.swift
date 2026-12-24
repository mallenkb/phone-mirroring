import Foundation

/// What the app knows about the phone it is trying to reach.
struct ExpectedPhone: Equatable, Sendable {
    /// Hardware serials this phone is saved under.
    var serials: [String]
    var macAddress: String?
    /// Saved model, used only when the phone won't report a serial.
    var model: String?
    /// Serials that belong to the user's other saved phones.
    var otherSerials: Set<String>
    /// Another saved phone has the same model, so the model proves nothing.
    var sharesModel: Bool
}

enum PhoneIdentity: Equatable, Sendable {
    /// It is the phone we wanted. `serial` is set when the phone reported one.
    case same(serial: String?)
    /// A different phone answered at this address.
    case other(serial: String?)
    /// The phone stopped answering before it could be checked.
    case unreadable
}

/// Checks that whoever answers at a Wi-Fi address is the phone the app meant to
/// reach. Addresses and `Android-3.local` names move between phones, so an
/// answer alone proves nothing. See INVARIANTS.md rule 29.
@MainActor
extension AppModel {
    func expectedPhone(for record: PairedPhoneRecord) -> ExpectedPhone {
        Self.expectedPhone(for: record, among: pairedPhones)
    }

    nonisolated static func expectedPhone(
        for record: PairedPhoneRecord,
        among records: [PairedPhoneRecord]
    ) -> ExpectedPhone {
        let others = records.filter { $0.id != record.id }
        let serials = hardwareSerials(for: record)
        let model = PairedPhoneStore.isSpecificDeviceName(record.displayName)
            ? PairedPhoneStore.normalizedDeviceName(record.displayName)
            : nil
        return ExpectedPhone(
            serials: serials,
            macAddress: record.wifiMACAddress,
            model: model,
            otherSerials: Set(others.flatMap(hardwareSerials)).subtracting(serials),
            sharesModel: others.contains {
                PairedPhoneStore.normalizedDeviceName($0.displayName) == model
            }
        )
    }

    /// Serials saved for a record. A discovery name such as
    /// `adb-R5GL84S76GE-defqta` carries the serial, so it counts too.
    nonisolated static func hardwareSerials(for record: PairedPhoneRecord) -> [String] {
        let saved = identitySerials(for: record)
        if !saved.isEmpty { return saved }
        return hardwareSerial(inServiceName: record.id).map { [$0] } ?? []
    }

    /// The serial inside a discovery name: `adb-<serial>` on port 5555,
    /// `adb-<serial>-<six characters>` when encrypted.
    nonisolated static func hardwareSerial(inServiceName name: String) -> String? {
        guard name.hasPrefix("adb-") else { return nil }
        let instance = name.dropFirst(4).split(separator: ".", maxSplits: 1).first ?? ""
        var parts = instance.split(separator: "-")
        if parts.count > 1, parts.last?.count == 6 { parts.removeLast() }
        let serial = parts.joined(separator: "-")
        guard serial.count >= 6, serial.contains(where: \.isNumber) else { return nil }
        return serial
    }

    /// The best of several announcements from one phone.
    nonisolated static func encryptedFirst(_ phones: [DiscoveredPhone]) -> DiscoveredPhone? {
        phones.enumerated().max {
            ($0.element.kind.preference, -$0.offset) < ($1.element.kind.preference, -$1.offset)
        }?.element
    }

    /// True when a listed device proves by its own serial that it isn't the
    /// phone with `serials`. An `ip:port` row proves nothing either way.
    nonisolated static func isKnownOtherPhone(
        _ device: AuthorizedADBDevice,
        thanSerials serials: [String]
    ) -> Bool {
        guard !serials.isEmpty else { return false }
        let serial = device.isUSB ? device.serial : hardwareSerial(inServiceName: device.serial)
        return serial.map { !serials.contains($0) } ?? false
    }

    /// Reads the phone's identity over a connected transport and compares it
    /// with the saved one. One short command in the normal case; the extra reads
    /// happen only when the serial doesn't match.
    nonisolated static func identifyPhone(
        at transport: String,
        expected: ExpectedPhone,
        adb: ADBController
    ) async -> PhoneIdentity {
        // A record that was never tied to hardware has nothing to compare
        // except the serials of the user's other phones.
        let serial = await connectedHardwareSerial(adb: adb, transportSerial: transport)
        if let serial {
            if expected.serials.contains(serial) { return .same(serial: serial) }
            if expected.otherSerials.contains(serial) { return .other(serial: serial) }
            if expected.serials.isEmpty { return .same(serial: serial) }
        }

        // Some phones report a different serial over USB than `ro.serialno`.
        let bootSerial = await phoneProperty("ro.boot.serialno", at: transport, adb: adb)
        if let bootSerial, expected.serials.contains(bootSerial) { return .same(serial: serial) }

        if serial == nil {
            guard let model = await phoneProperty("ro.product.model", at: transport, adb: adb) else {
                // A new phone with nothing saved to compare against.
                return expected.serials.isEmpty && expected.otherSerials.isEmpty
                    ? .same(serial: nil)
                    : .unreadable
            }
            let matches = !expected.sharesModel
                && expected.model == PairedPhoneStore.normalizedDeviceName(model)
            return matches || (expected.model == nil && expected.otherSerials.isEmpty)
                ? .same(serial: nil)
                : .other(serial: nil)
        }

        // The saved serial can be out of date. The same Wi-Fi hardware address
        // on the same model is the only other proof that this is the phone.
        if let expectedMAC = PairedPhoneRecord.normalizedMACAddress(expected.macAddress),
           let model = await phoneProperty("ro.product.model", at: transport, adb: adb),
           expected.model == PairedPhoneStore.normalizedDeviceName(model) {
            let mac = await Task.detached {
                let route = adb.run(
                    ["-s", transport, "shell", "ip", "route"],
                    timeout: wirelessHandoffRouteQueryTimeout
                )
                return resolveWiFiMACAddress(adb: adb, serial: transport, routeOutput: route)
            }.value
            if PairedPhoneRecord.normalizedMACAddress(mac) == expectedMAC {
                return .same(serial: serial)
            }
        }
        return .other(serial: serial)
    }

    private nonisolated static func phoneProperty(
        _ name: String,
        at transport: String,
        adb: ADBController
    ) async -> String? {
        let result = await Task.detached {
            adb.runResult(["-s", transport, "shell", "getprop", name], timeout: wirelessHandoffShellTimeout)
        }.value
        let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, !value.isEmpty, value.count <= 256,
              !value.localizedCaseInsensitiveContains("error") else { return nil }
        return value
    }

    nonisolated static func dropOtherPhone(at address: String, adb: ADBController) async {
        forgetWirelessRouteVerification(address)
        Logger.log("A different phone answered at \(address); disconnecting it")
        await Task.detached {
            _ = adb.run(["disconnect", address], timeout: 2)
        }.value
    }

    /// The saved phone that is really at `transport`. `likely` is the best guess
    /// from an address or a name, and is used only if the phone confirms it.
    func savedPhone(
        answeringAt transport: String,
        likely: PairedPhoneRecord?
    ) async -> (record: PairedPhoneRecord?, serial: String?) {
        let adb = self.adb
        let serial = await Self.connectedHardwareSerial(adb: adb, transportSerial: transport)
        if let serial,
           let record = pairedPhones.first(where: { Self.hardwareSerials(for: $0).contains(serial) }) {
            return (record, serial)
        }
        guard let likely else { return (nil, serial) }
        guard case .same = await Self.identifyPhone(
            at: transport, expected: expectedPhone(for: likely), adb: adb
        ) else { return (nil, serial) }
        correctSavedSerial(of: likely.id, to: serial)
        return (pairedPhones.first { $0.id == likely.id } ?? likely, serial)
    }

    /// Replaces an out-of-date serial once the phone has proven it is this one.
    func correctSavedSerial(of recordID: String, to serial: String?) {
        guard let serial, let index = pairedPhones.firstIndex(where: { $0.id == recordID }),
              !Self.hardwareSerials(for: pairedPhones[index]).contains(serial) else { return }
        Logger.log("Correcting the saved serial of \(pairedPhones[index].displayName)")
        pairedPhones[index].usbSerial = serial
        if !Self.isWirelessADBTarget(pairedPhones[index].lastAddress) {
            pairedPhones[index].lastAddress = pairedPhones[index].resolvedWiFiAddress ?? serial
        }
        store.save(pairedPhones)
    }

    /// Removes addresses that turned out to be another phone's, so the app stops
    /// dialing them for this one. The phone is still found by its serial.
    func forgetAddresses(_ addresses: [String], for recordID: String) {
        guard !addresses.isEmpty,
              let index = pairedPhones.firstIndex(where: { $0.id == recordID }) else { return }
        var record = pairedPhones[index]
        guard let serial = Self.hardwareSerials(for: record).first else { return }
        let hosts = Set(addresses.compactMap(Self.host(in:)))
        if let address = record.resolvedWiFiAddress, addresses.contains(address) {
            record.wifiAddress = nil
            record.wifiAddressLastVerifiedAt = nil
            record.wifiNetworkFingerprint = nil
            if Self.isWirelessADBTarget(record.lastAddress) { record.lastAddress = serial }
            if record.usbSerial == nil { record.usbSerial = serial }
        }
        if let ip = record.observedWiFiIPAddress, hosts.contains(ip) { record.observedWiFiIPAddress = nil }
        guard record != pairedPhones[index] else { return }
        Logger.log("Forgetting an address of \(record.displayName) that belongs to another phone")
        pairedPhones[index] = record
        store.save(pairedPhones)
    }

    /// Keeps saved phones apart before one is written. Returns the id to save
    /// under: an address is never an id for a phone whose serial is known.
    func reconcileSavedPhones(
        id: String,
        displayName: String,
        serial: String?,
        wifiAddress: String?,
        macAddress: String?
    ) -> String {
        guard let serial, !Self.isWirelessADBTarget(serial) else { return id }
        // The same model on the same Wi-Fi hardware address is one phone saved
        // with an old serial.
        if let mac = PairedPhoneRecord.normalizedMACAddress(macAddress),
           let stale = pairedPhones.first(where: {
               $0.wifiMACAddress == mac
                   && !Self.hardwareSerials(for: $0).contains(serial)
                   && PairedPhoneStore.normalizedDeviceName($0.displayName)
                       == PairedPhoneStore.normalizedDeviceName(displayName)
           }) {
            correctSavedSerial(of: stale.id, to: serial)
        }
        if let wifiAddress {
            for record in pairedPhones where record.resolvedWiFiAddress == wifiAddress {
                let serials = Self.hardwareSerials(for: record)
                if !serials.isEmpty, !serials.contains(serial) {
                    forgetAddresses([wifiAddress], for: record.id)
                }
            }
        }
        guard id.contains(":") else { return id }
        if let holder = pairedPhones.first(where: { $0.id == id }) {
            let serials = Self.hardwareSerials(for: holder)
            if serials.isEmpty || serials.contains(serial) { return id }
        }
        return pairedPhones.first { Self.hardwareSerials(for: $0).contains(serial) }?.id ?? serial
    }
}
