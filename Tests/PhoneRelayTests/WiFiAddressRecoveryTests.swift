import XCTest
@testable import PhoneRelay

final class WiFiAddressRecoveryTests: XCTestCase {

    // MARK: - MAC normalization

    func testNormalizedMACUppercasesAndColonizes() {
        XCTAssertEqual(PairedPhoneRecord.normalizedMACAddress("AA:BB:CC:DD:EE:FF"), "aa:bb:cc:dd:ee:ff")
        XCTAssertEqual(PairedPhoneRecord.normalizedMACAddress("aa-bb-cc-dd-ee-ff"), "aa:bb:cc:dd:ee:ff")
    }

    func testNormalizedMACPadsLeadingZeroOctets() {
        // BSD `arp` strips leading zeros; we must pad so it matches sysfs form.
        XCTAssertEqual(PairedPhoneRecord.normalizedMACAddress("8:0:27:1a:2b:3c"), "08:00:27:1a:2b:3c")
    }

    func testNormalizedMACRejectsUnusableInput() {
        XCTAssertNil(PairedPhoneRecord.normalizedMACAddress(nil))
        XCTAssertNil(PairedPhoneRecord.normalizedMACAddress("(incomplete)"))
        XCTAssertNil(PairedPhoneRecord.normalizedMACAddress("00:00:00:00:00:00"))
        XCTAssertNil(PairedPhoneRecord.normalizedMACAddress("gg:hh:ii:jj:kk:ll"))
        XCTAssertNil(PairedPhoneRecord.normalizedMACAddress("aa:bb:cc:dd:ee"))
    }

    // MARK: - ip route / ip addr parsing

    func testWifiInterfaceNameFromRoute() {
        let route = """
        192.168.1.0/24 dev wlan0 proto kernel scope link src 192.168.1.50
        default via 192.168.1.1 dev wlan0
        """
        XCTAssertEqual(AppModel.wifiInterfaceName(in: route), "wlan0")
    }

    func testWifiInterfaceNameNilWithoutWlan() {
        let route = "default via 10.0.0.1 dev rmnet0"
        XCTAssertNil(AppModel.wifiInterfaceName(in: route))
    }

    func testMacAddressFromLinkOutput() {
        let output = """
        24: wlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc mq state UP
            link/ether 08:00:27:1a:2b:3c brd ff:ff:ff:ff:ff:ff
            inet 192.168.1.50/24 brd 192.168.1.255 scope global wlan0
        """
        XCTAssertEqual(AppModel.macAddress(inLinkOutput: output), "08:00:27:1a:2b:3c")
    }

    // MARK: - ARP parsing

    func testParseARPTableSkipsIncomplete() {
        let output = """
        ? (192.168.1.1) at 0:11:22:33:44:55 on en0 ifscope [ethernet]
        ? (192.168.1.73) at 8c:85:90:a:b:3c on en0 ifscope [ethernet]
        ? (192.168.1.99) at (incomplete) on en0 ifscope [ethernet]
        """
        let map = WiFiAddressRecovery.parseARPTable(output)
        XCTAssertEqual(map["192.168.1.1"], "00:11:22:33:44:55")
        XCTAssertEqual(map["192.168.1.73"], "8c:85:90:0a:0b:3c")
        XCTAssertNil(map["192.168.1.99"])
    }

    // MARK: - Subnet math

    func testSubnetPrefixFromIPv4() {
        XCTAssertEqual(WiFiAddressRecovery.subnetPrefix(forIPv4: "192.168.1.42"), "192.168.1.")
        XCTAssertNil(WiFiAddressRecovery.subnetPrefix(forIPv4: "not-an-ip"))
    }

    func testSubnetHostsCoversUsableRange() {
        let hosts = WiFiAddressRecovery.subnetHosts(prefix: "192.168.1.")
        XCTAssertEqual(hosts.count, 254)
        XCTAssertEqual(hosts.first, "192.168.1.1")
        XCTAssertEqual(hosts.last, "192.168.1.254")
    }

    func testSubnetPrefixesExpandInterfaceNetmask() {
        let prefixes = WiFiAddressRecovery.subnetPrefixes(
            forIPv4: "192.168.68.54",
            netmask: "255.255.252.0"
        )
        XCTAssertEqual(prefixes, ["192.168.68.", "192.168.69.", "192.168.70.", "192.168.71."])
    }

    func testSubnetPrefixesForPlain24() {
        let prefixes = WiFiAddressRecovery.subnetPrefixes(
            forIPv4: "10.0.3.42",
            netmask: "255.255.255.0"
        )
        XCTAssertEqual(prefixes, ["10.0.3."])
    }

    func testSubnetPrefixesLimitExpansionAndHandleLastIPv4Block() {
        XCTAssertEqual(
            WiFiAddressRecovery.subnetPrefixes(forIPv4: "10.2.3.4", netmask: "0.0.0.0"),
            ["10.2.3."]
        )
        XCTAssertEqual(
            WiFiAddressRecovery.subnetPrefixes(forIPv4: "255.255.255.1", netmask: "255.255.255.0"),
            ["255.255.255."]
        )
    }

    func testSubnetPrefixesPrioritizeLastKnownThenDedupe() {
        let prefixes = WiFiAddressRecovery.subnetPrefixes(
            lastKnownIP: "192.168.1.50:5555",
            localSubnets: ["10.0.0.", "192.168.1."]
        )
        XCTAssertEqual(prefixes, ["192.168.1.", "10.0.0."])
    }

    func testIPv4HostStripsPort() {
        XCTAssertEqual(WiFiAddressRecovery.ipv4Host(in: "192.168.1.50:5555"), "192.168.1.50")
        XCTAssertEqual(WiFiAddressRecovery.ipv4Host(in: "192.168.1.50"), "192.168.1.50")
        XCTAssertNil(WiFiAddressRecovery.ipv4Host(in: "adb-ABCDEF-x._adb-tls-connect"))
    }

    // MARK: - MAC matching

    func testMatchIPPrefersOpenHostOnMACCollision() {
        let arp = ["192.168.1.10": "aa:bb:cc:dd:ee:ff", "192.168.1.20": "aa:bb:cc:dd:ee:ff"]
        let match = WiFiAddressRecovery.matchIP(
            forMAC: "AA:BB:CC:DD:EE:FF",
            in: arp,
            preferring: ["192.168.1.20"]
        )
        XCTAssertEqual(match, "192.168.1.20")
    }

    func testMatchIPNilWhenNoMACMatch() {
        let arp = ["192.168.1.10": "11:22:33:44:55:66"]
        XCTAssertNil(WiFiAddressRecovery.matchIP(forMAC: "aa:bb:cc:dd:ee:ff", in: arp, preferring: []))
        XCTAssertNil(WiFiAddressRecovery.matchIP(forMAC: nil, in: arp, preferring: []))
    }

    // MARK: - Identity fallback

    func testPrioritizedIdentityCandidatesDialNearestFirst() {
        let hosts = ["10.0.0.9", "192.168.1.7", "192.168.1.42", "192.168.2.3"]
        XCTAssertEqual(
            WiFiAddressRecovery.prioritizedIdentityCandidates(hosts, lastKnownIP: "192.168.1.42:5555"),
            ["192.168.1.42", "192.168.1.7", "10.0.0.9", "192.168.2.3"]
        )
        XCTAssertEqual(
            WiFiAddressRecovery.prioritizedIdentityCandidates(hosts, lastKnownIP: nil),
            hosts
        )
    }

    func testMatchByADBIdentityMatchesSerialWithoutDialingFarHosts() async {
        let dialed = CommandRecorder()
        let match = await WiFiAddressRecovery.matchByADBIdentity(
            openHosts: ["192.168.1.4", "192.168.1.9"],
            target: .init(
                macAddress: nil,
                usbSerial: "R5CT1234",
                displayName: "Android device",
                lastKnownIP: "192.168.1.9:5555"
            ),
            port: 5555,
            runADB: { arguments, _ in
                dialed.record(arguments)
                if arguments.first == "connect" { return "connected to 192.168.1.9:5555" }
                if arguments.contains("ro.serialno") { return "R5CT1234\n" }
                return "SM-S906B\n"
            }
        )
        XCTAssertEqual(match, "192.168.1.9")
        // Last-known-first ordering matched on the first dial, so the other
        // open host was never touched.
        XCTAssertFalse(dialed.all.contains { $0.contains { $0.contains("192.168.1.4") } })
    }

    func testMatchByADBIdentityDisconnectsNonMatches() async {
        let dialed = CommandRecorder()
        let match = await WiFiAddressRecovery.matchByADBIdentity(
            openHosts: ["192.168.1.4"],
            target: .init(
                macAddress: nil,
                usbSerial: "R5CT1234",
                displayName: "Android device",
                lastKnownIP: nil
            ),
            port: 5555,
            runADB: { arguments, _ in
                dialed.record(arguments)
                if arguments.first == "connect" { return "connected to 192.168.1.4:5555" }
                if arguments.contains("ro.serialno") { return "SOMEONE-ELSE\n" }
                return "SHIELD Android TV\n"
            }
        )
        XCTAssertNil(match)
        XCTAssertTrue(dialed.all.contains(["disconnect", "192.168.1.4:5555"]))
    }

    func testMatchingModelCannotOverrideDifferentUSBSerial() async {
        let match = await WiFiAddressRecovery.matchByADBIdentity(
            openHosts: ["192.168.1.4"],
            target: .init(macAddress: nil, usbSerial: "R5CT1234", displayName: "SM-S906B", lastKnownIP: nil),
            port: 5555,
            runADB: { arguments, _ in
                if arguments.first == "connect" { return "connected to 192.168.1.4:5555" }
                if arguments.contains("ro.serialno") { return "SOMEONE-ELSE" }
                return "SM-S906B"
            }
        )
        XCTAssertNil(match)
    }

    func testMatchByADBIdentityStopsAtTimeBudget() async {
        let dialed = CommandRecorder()
        let start = Date(timeIntervalSince1970: 0)
        let match = await WiFiAddressRecovery.matchByADBIdentity(
            openHosts: ["192.168.1.4", "192.168.1.9"],
            target: .init(
                macAddress: nil,
                usbSerial: "R5CT1234",
                displayName: "Android device",
                lastKnownIP: "192.168.1.4:5555"
            ),
            port: 5555,
            timeBudget: 12,
            // The clock jumps past the deadline as soon as the first host has
            // been dialed, so the walk must stop before the second.
            now: { dialed.all.isEmpty ? start : start.addingTimeInterval(30) },
            runADB: { arguments, _ in
                dialed.record(arguments)
                if arguments.first == "connect" { return "connected to 192.168.1.4:5555" }
                if arguments.contains("ro.serialno") { return "SOMEONE-ELSE\n" }
                return "SHIELD Android TV\n"
            }
        )
        XCTAssertNil(match)
        XCTAssertFalse(dialed.all.contains { $0.contains { $0.contains("192.168.1.9") } })
    }

    // MARK: - recover() driver (MAC path is adb-free)

    func testRecoverResolvesViaMACMatch() async {
        let resolved = await WiFiAddressRecovery.recover(
            adb: ADBController(),
            target: .init(
                macAddress: "AA:BB:CC:DD:EE:FF",
                usbSerial: nil,
                displayName: "Pixel 8",
                lastKnownIP: "192.168.1.50:5555"
            ),
            sweep: { _ in ["192.168.1.73"] },
            readARP: { ["192.168.1.73": "aa:bb:cc:dd:ee:ff"] },
            localSubnets: { ["192.168.1."] }
        )
        XCTAssertEqual(resolved, "192.168.1.73:5555")
    }

    /// The saved MAC answering ARP on a host whose :5555 is closed is a phone
    /// that rebooted: present on the LAN, listener gone. Returning that address
    /// only made every dial fail and hid the "plug in once" verdict.
    func testRecoverReportsClosedListenerWhenMACHostHasNoOpenPort() async {
        let outcome = await WiFiAddressRecovery.recoverDetailed(
            adb: ADBController(),
            target: .init(
                macAddress: "AA:BB:CC:DD:EE:FF",
                usbSerial: "SERIAL1",
                displayName: "Pixel 8",
                lastKnownIP: "192.168.1.50"
            ),
            sweep: { _ in [] },
            readARP: { ["192.168.1.73": "aa:bb:cc:dd:ee:ff"] },
            localSubnets: { ["192.168.1."] },
            runADB: { _, _ in
                XCTFail("A phone found by MAC with a closed port must not trigger identity dials")
                return ""
            }
        )
        XCTAssertNil(outcome.address)
        XCTAssertTrue(outcome.didSweep)
        XCTAssertEqual(outcome.phoneHostWithClosedPort, "192.168.1.73")
        XCTAssertTrue(outcome.foundNoADBListener)
    }

    func testRecoverReturnsNilWhenNothingMatches() async {
        let resolved = await WiFiAddressRecovery.recover(
            adb: ADBController(),
            target: .init(
                macAddress: "AA:BB:CC:DD:EE:FF",
                usbSerial: nil,
                displayName: "Pixel 8",
                lastKnownIP: "192.168.1.50:5555"
            ),
            sweep: { _ in [] },
            readARP: { ["192.168.1.73": "11:22:33:44:55:66"] },
            localSubnets: { ["192.168.1."] }
        )
        XCTAssertNil(resolved)
    }

    func testRecoverNoSubnetReturnsNil() async {
        let resolved = await WiFiAddressRecovery.recover(
            adb: ADBController(),
            target: .init(macAddress: "aa:bb:cc:dd:ee:ff", usbSerial: nil, displayName: "X", lastKnownIP: nil),
            sweep: { _ in [] },
            readARP: { [:] },
            localSubnets: { [] }
        )
        XCTAssertNil(resolved)
    }

    // MARK: - Outcome evidence ("moved" vs "no listener anywhere")

    /// A completed sweep with nothing on :5555 is the phone's tcpip listener
    /// being gone — the case only a cable fixes.
    func testRecoverDetailedReportsMissingListenerWhenSweepFindsNoOpenPort() async {
        let outcome = await WiFiAddressRecovery.recoverDetailed(
            adb: ADBController(),
            target: .init(
                macAddress: "AA:BB:CC:DD:EE:FF",
                usbSerial: nil,
                displayName: "Pixel 8",
                lastKnownIP: "192.168.1.50:5555"
            ),
            sweep: { _ in [] },
            readARP: { ["192.168.1.73": "11:22:33:44:55:66"] },
            localSubnets: { ["192.168.1."] }
        )
        XCTAssertNil(outcome.address)
        XCTAssertTrue(outcome.didSweep)
        XCTAssertEqual(outcome.openHostCount, 0)
        XCTAssertTrue(outcome.foundNoADBListener)
    }

    /// Hosts answering on :5555 mean wireless adb is alive on this LAN; the
    /// phone simply wasn't matched. Telling the user to plug in would be wrong.
    func testRecoverDetailedDoesNotClaimMissingListenerWhenPortsAreOpen() async {
        let outcome = await WiFiAddressRecovery.recoverDetailed(
            adb: ADBController(),
            target: .init(
                macAddress: "AA:BB:CC:DD:EE:FF",
                usbSerial: nil,
                displayName: "Pixel 8",
                lastKnownIP: "192.168.1.50:5555"
            ),
            sweep: { _ in ["192.168.1.44"] },
            readARP: { ["192.168.1.73": "11:22:33:44:55:66"] },
            localSubnets: { ["192.168.1."] },
            runADB: { arguments, _ in
                arguments.first == "connect" ? "connected to 192.168.1.44:5555" : "SOMEONE-ELSE\n"
            }
        )
        XCTAssertNil(outcome.address)
        XCTAssertTrue(outcome.didSweep)
        XCTAssertEqual(outcome.openHostCount, 1)
        XCTAssertFalse(outcome.foundNoADBListener)
    }

    /// No subnet to scan means no evidence at all — never a listener verdict.
    func testRecoverDetailedWithoutSweepMakesNoListenerClaim() async {
        let outcome = await WiFiAddressRecovery.recoverDetailed(
            adb: ADBController(),
            target: .init(macAddress: "aa:bb:cc:dd:ee:ff", usbSerial: nil, displayName: "X", lastKnownIP: nil),
            sweep: { _ in [] },
            readARP: { [:] },
            localSubnets: { [] }
        )
        XCTAssertFalse(outcome.didSweep)
        XCTAssertFalse(outcome.foundNoADBListener)
    }
}

/// Thread-safe recorder for the adb commands a fake `runADB` closure receives —
/// the closure runs inside `Task.detached`, so plain test-case state won't do.
private final class CommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [[String]] = []

    func record(_ arguments: [String]) {
        lock.lock()
        defer { lock.unlock() }
        commands.append(arguments)
    }

    var all: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return commands
    }
}

/// Recently seen hosts are tried before the full subnet sweep.
final class WiFiRecoveryRecentHostsTests: XCTestCase {
    func testRecentLANHostsKeepOnlySearchedSubnetsAndSkipBroadcast() {
        let arp = [
            "192.168.68.1": "dc:62:79:68:9d:38",
            "192.168.68.50": "dc:cc:e6:23:e7:4c",
            "192.168.71.255": "ff:ff:ff:ff:ff:ff",
            "10.0.0.5": "aa:aa:aa:aa:aa:aa"
        ]
        XCTAssertEqual(
            WiFiAddressRecovery.recentLANHosts(in: arp, prefixes: ["192.168.68.", "192.168.71."]),
            ["192.168.68.1", "192.168.68.50"]
        )
    }

    func testPhoneAmongRecentHostsIsFoundWithoutAFullSweep() async {
        let sweeps = SweepRecorder()
        let outcome = await WiFiAddressRecovery.recoverDetailed(
            adb: ADBController(),
            target: .init(macAddress: nil, usbSerial: "RFCT10ZLTAJ", displayName: "SM S906B", lastKnownIP: "192.168.68.64"),
            sweep: { hosts in
                sweeps.record(hosts.count)
                return hosts.filter { $0 == "192.168.68.50" }
            },
            readARP: { ["192.168.68.50": "dc:cc:e6:23:e7:4c", "192.168.68.1": "dc:62:79:68:9d:38"] },
            localSubnets: { ["192.168.68."] },
            runADB: { arguments, _ in
                if arguments.first == "connect" { return "connected to \(arguments[1])" }
                if arguments.contains("ro.serialno") { return "RFCT10ZLTAJ\n" }
                return ""
            }
        )
        XCTAssertEqual(outcome.address, "192.168.68.50:5555")
        XCTAssertEqual(sweeps.counts, [2], "only the two recently seen hosts should be probed")
    }
}

private final class SweepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []
    func record(_ count: Int) { lock.withLock { values.append(count) } }
    var counts: [Int] { lock.withLock { values } }
}
