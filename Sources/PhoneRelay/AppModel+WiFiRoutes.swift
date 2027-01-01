import Foundation

/// Picks the Wi-Fi connection to use for a phone: encrypted when the phone
/// offers it, port 5555 otherwise. See INVARIANTS.md rules 2 and 29.
@MainActor
extension AppModel {
    /// How long a reconnect waits for the encrypted service of a phone that has
    /// offered one before. Port 5555 answers first at launch, so without this
    /// the encrypted connection would never be chosen.
    nonisolated static let encryptedWiFiWait: TimeInterval = 1
    /// A phone that refused an encrypted connection is asked again after this.
    nonisolated static let encryptedWiFiRefusalWindow: TimeInterval = 60 * 60
    /// Android 17 turns Wireless debugging back on by itself, so it doesn't
    /// need port 5555 opened as a backup.
    nonisolated static let firstSDKThatRestoresWirelessDebugging = 37

    nonisolated static func refusedEncryptedWiFiRecently(
        _ record: PairedPhoneRecord,
        now: Date = Date()
    ) -> Bool {
        guard let refusedAt = record.encryptedWiFiRefusedAt else { return false }
        return now.timeIntervalSince(refusedAt) < encryptedWiFiRefusalWindow
    }

    /// Notes which saved phones are offering encrypted Wi-Fi right now.
    func noteEncryptedWiFi(offeredBy phones: [DiscoveredPhone]) {
        let encrypted = phones.filter { $0.kind == .wirelessDebugging }
        guard !encrypted.isEmpty else { return }
        for record in pairedPhones
        where record.offersEncryptedWiFi != true
            && Self.serialMatchedPhone(for: record, in: encrypted) != nil {
            updateSavedPhone(record.id) { $0.offersEncryptedWiFi = true }
        }
    }

    func noteEncryptedWiFi(worked: Bool, for recordID: String) {
        updateSavedPhone(recordID) {
            $0.encryptedWiFiRefusedAt = worked ? nil : Date()
            if worked { $0.offersEncryptedWiFi = true }
        }
    }

    private func updateSavedPhone(_ id: String, _ change: (inout PairedPhoneRecord) -> Void) {
        guard let index = pairedPhones.firstIndex(where: { $0.id == id }) else { return }
        var record = pairedPhones[index]
        change(&record)
        guard record != pairedPhones[index] else { return }
        pairedPhones[index] = record
        store.save(pairedPhones)
    }

    /// Whether a phone connected on port 5555 is offering something better, or
    /// usually does.
    func shouldLookForEncryptedWiFi(insteadOf address: String, for record: PairedPhoneRecord?) -> Bool {
        guard let record, Self.isLegacyWirelessAddress(address),
              !Self.refusedEncryptedWiFiRecently(record) else { return false }
        return record.offersEncryptedWiFi == true
            || Self.serialMatchedPhone(for: record, in: discoveredPhones)?.kind == .wirelessDebugging
    }

    /// Where this phone is announcing itself now. Waits briefly for the
    /// encrypted service when the phone usually offers it.
    func livePhone(for record: PairedPhoneRecord, allowSingleCandidate: Bool) async -> DiscoveredPhone? {
        func current() -> DiscoveredPhone? {
            Self.rememberedConnectablePhone(
                for: record,
                in: discoveredPhones.filter {
                    Self.isAllowedConnectablePhone(
                        $0,
                        allowLegacyCompatibility: legacyWirelessCompatibilityEnabled
                    )
                },
                allowSingleCandidateFallback: allowSingleCandidate
            )
        }
        guard record.offersEncryptedWiFi == true,
              !Self.refusedEncryptedWiFiRecently(record),
              record.resolvedWiFiAddress.map(Self.isLegacyWirelessAddress) ?? true
        else { return current() }

        let deadline = Date().addingTimeInterval(Self.encryptedWiFiWait)
        while current()?.kind != .wirelessDebugging {
            guard !Task.isCancelled else { return nil }
            guard Date() < deadline else {
                // Wireless debugging looks off. Don't slow the next connection
                // down for it; seeing it announced again restores the wait.
                updateSavedPhone(record.id) { $0.offersEncryptedWiFi = nil }
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return current()
    }

    /// Connects to a saved phone over Wi-Fi: where it is announcing itself, then
    /// its saved address, then port 5555. Only the right phone is accepted.
    func dialSavedPhone(
        _ record: PairedPhoneRecord,
        live: DiscoveredPhone?,
        authorizedAddress: String?,
        includeSavedAddress: Bool,
        attempts: Int = 2,
        ownsPairingState: Bool = false
    ) async -> RememberedWirelessConnectResult {
        let adb = self.adb
        let legacy = legacyWirelessCompatibilityEnabled
        let expected = expectedPhone(for: record)
        func dial(_ addresses: [String], attempts: Int) async -> RememberedWirelessConnectResult {
            guard let first = addresses.first else {
                return RememberedWirelessConnectResult(
                    connectedAddress: nil, connectAttempts: 0, noRouteToHostFailures: 0
                )
            }
            return await Self.connectToRememberedWirelessReadiness(
                adb: adb,
                savedAddress: first,
                candidateAddresses: addresses,
                expected: expected,
                allowLegacyCompatibility: legacy,
                restrictDialsToReachableOrStable: true,
                readinessAttempts: attempts,
                delayNanoseconds: Self.wirelessHandoffRetryDelayNanoseconds,
                preflightLocalNetworkAccess: { address in
                    await Self.preflightLocalNetworkAccess(address: address)
                },
                connectTimeout: Self.wirelessHandoffConnectTimeout,
                shellTimeout: Self.wirelessHandoffShellTimeout
            )
        }

        let route = Self.wifiDialOrder(
            live: live?.address,
            authorized: authorizedAddress,
            saved: includeSavedAddress ? record.resolvedWiFiAddress : nil,
            avoidEncrypted: Self.refusedEncryptedWiFiRecently(record),
            allowLegacyCompatibility: legacy
        )
        // Dial the phone's current address by itself first. Probing old
        // addresses beside it would only delay the picture.
        let first = Array(route.prefix(1))
        let rest = Array(route.dropFirst())
        let sources = route.map { address in
            if address == live?.address { return "discovered" }
            if address == authorizedAddress { return "authorized" }
            if address == record.resolvedWiFiAddress { return "saved" }
            return "fallback"
        }
        Logger.local("Wi-Fi dial order=\(sources.isEmpty ? "none" : sources.joined(separator: ","))")
        let triesEncrypted = first.first.map { !Self.isLegacyWirelessAddress($0) } ?? false
        func dialRoute() async -> RememberedWirelessConnectResult {
            var result = await dial(first, attempts: triesEncrypted && !rest.isEmpty ? 1 : attempts)
            if result.connectedAddress == nil, !rest.isEmpty, !Task.isCancelled {
                let fallback = await dial(rest, attempts: attempts)
                result.connectedAddress = fallback.connectedAddress
                result.phoneSerial = fallback.phoneSerial
                result.connectAttempts += fallback.connectAttempts
                result.noRouteToHostFailures += fallback.noRouteToHostFailures
                result.sawReachableNoRoute = result.sawReachableNoRoute || fallback.sawReachableNoRoute
                result.otherPhoneAddresses += fallback.otherPhoneAddresses
            }
            return result
        }
        var result = await dialRoute()
        // A blocked adb server fails the encrypted address and port 5555 alike,
        // so neither was really tried. Dial both again through a new server.
        if result.connectedAddress == nil, result.sawNoRouteToHost, !Task.isCancelled,
           await replaceADBServerStartedElsewhere(ownsPairingState: ownsPairingState) {
            result = await dialRoute()
        }
        guard !Task.isCancelled else { return result }

        correctSavedSerial(of: record.id, to: result.phoneSerial)
        forgetAddresses(result.otherPhoneAddresses, for: record.id)
        if let connected = result.connectedAddress {
            if !Self.isLegacyWirelessAddress(connected) {
                noteEncryptedWiFi(worked: true, for: record.id)
            } else if live?.kind == .wirelessDebugging, live?.address == first.first,
                      record.resolvedWiFiAddress.map(Self.isLegacyWirelessAddress) ?? true {
                // One that worked last time is asked again, since a dropped
                // connection looks the same as a refusal.
                Logger.log("\(record.displayName) turned down the encrypted connection; using port 5555")
                noteEncryptedWiFi(worked: false, for: record.id)
            }
        }
        return result
    }

    /// Addresses to try, best first: encrypted ones, then port 5555.
    nonisolated static func wifiDialOrder(
        live: String?,
        authorized: String?,
        saved: String?,
        avoidEncrypted: Bool,
        allowLegacyCompatibility: Bool
    ) -> [String] {
        let known = [live, authorized, saved].compactMap { $0 }
        let resolved = known.filter { localNetworkEndpointParts(from: $0) != nil }
        // adb also accepts its own service name, a step slower than an address.
        let encrypted = resolved.filter { !isLegacyWirelessAddress($0) }
            + known.filter { $0.contains("._adb-tls-connect") }
        let legacy = allowLegacyCompatibility
            ? resolved.compactMap { host(in: $0).map { "\($0):\(legacyADBWirelessPort)" } }
            : []
        let ordered = avoidEncrypted ? legacy + encrypted : encrypted + legacy
        var seen = Set<String>()
        return ordered.filter { seen.insert($0).inserted }
    }

    /// Opens port 5555 beside an encrypted connection on phones that switch
    /// Wireless debugging off when they leave Wi-Fi, so they can still be
    /// reached afterwards. Returns the address to use now. Runs only while
    /// nothing is mirroring, because it restarts the phone's debugging service.
    func addWiFiBackup(besides address: String, record: PairedPhoneRecord?) async -> String {
        guard legacyWirelessCompatibilityEnabled,
              !isMirroring, mirrorSession == nil, mirrorLaunchTask == nil,
              Self.shouldPromoteToLegacyTCPIP(connectedAddress: address)
        else { return address }
        let adb = self.adb
        let sdk = await Task.detached {
            adb.run(
                ["-s", address, "shell", "getprop", "ro.build.version.sdk"],
                timeout: Self.wirelessHandoffShellTimeout
            )
        }.value
        if let level = Int(sdk.trimmingCharacters(in: .whitespacesAndNewlines)),
           level >= Self.firstSDKThatRestoresWirelessDebugging { return address }
        if let host = Self.host(in: address),
           await Self.adbTCPPortProbe("\(host):\(Self.legacyADBWirelessPort)") { return address }

        let preflight: (String) async -> Void = { await Self.preflightLocalNetworkAccess(address: $0) }
        let backup: String
        switch await Self.promoteToLegacyTCPIP(
            adb: adb, sourceSerial: address, preflightLocalNetworkAccess: preflight
        ) {
        case .unavailable: return address
        case .promoted(let legacy), .transportLost(let legacy): backup = legacy
        }
        guard !Task.isCancelled else { return address }
        // The restart usually moves the encrypted port, so look for it again.
        let expected = record.map { expectedPhone(for: $0) }
        let host = Self.host(in: address)
        let deadline = Date().addingTimeInterval(Self.encryptedWiFiWait)
        var encrypted: String?
        while encrypted == nil, Date() < deadline, !Task.isCancelled {
            let phones = await Task.detached { adb.connectableMDNSTargets() }.value
            encrypted = phones.first {
                $0.kind == .wirelessDebugging && Self.host(in: $0.address) == host
            }?.address
            if encrypted == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        let result = await Self.connectToRememberedWirelessReadiness(
            adb: adb,
            savedAddress: backup,
            candidateAddresses: [encrypted, backup].compactMap { $0 },
            expected: expected,
            allowLegacyCompatibility: true,
            readinessAttempts: 2,
            preflightLocalNetworkAccess: preflight
        )
        return result.connectedAddress ?? backup
    }

    /// True while the picture travels over port 5555, which isn't encrypted.
    var isMirroringUnencrypted: Bool {
        hasActiveMirrorSession
            && (selectedDevice.adbSerial.map(Self.isLegacyWirelessAddress) ?? false)
    }
}
