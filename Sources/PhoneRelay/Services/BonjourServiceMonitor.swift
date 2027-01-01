import Foundation
import Network

/// Whether macOS lets Phone Relay use the local network.
enum LocalNetworkAccess: String, Equatable, Sendable {
    /// macOS has not answered yet.
    case checking
    case unavailable
    case allowed
    case blocked
}

protocol BonjourBrowsing: AnyObject, Sendable {
    var stateUpdateHandler: (@Sendable (NWBrowser.State) -> Void)? { get set }
    var browseResultsChangedHandler: (@Sendable (Set<NWBrowser.Result>, Set<NWBrowser.Result.Change>) -> Void)? { get set }
    func start(queue: DispatchQueue)
    func cancel()
}

extension NWBrowser: BonjourBrowsing {}

/// Persistent Bonjour browsers for the adb service types. Replaces the
/// spawn-and-kill `dns-sd -B` sweeps: the browsers stay subscribed, so macOS
/// pushes add/remove events the instant a phone starts or stops advertising,
/// and the idle cost is zero — no processes, no per-poll browse windows.
/// Discovery still resolves a service to `host:port` with one short
/// `dns-sd -L` when it first appears; `ADBController` caches that until the
/// service disappears.
final class BonjourServiceMonitor: @unchecked Sendable {
    static let shared = BonjourServiceMonitor()

    enum ServiceSnapshot {
        /// Browsers are starting and have not yet produced a complete view.
        case warming
        /// Every browser is ready, including a valid empty result.
        case available([ADBController.DNSService])
        /// At least one browser is waiting, failed, or cancelled.
        case unavailable
    }

    /// Same set (and semantics) as the legacy sweep in
    /// `ADBController.dnsServiceDiscoveredPhones`.
    nonisolated static let serviceTypes = [
        "_adb-tls-connect._tcp",
        "_adb._tcp",
        "_adb-tls-pairing._tcp"
    ]

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "phonerelay.bonjour-monitor", qos: .utility)
    private let makeBrowser: (String) -> any BonjourBrowsing
    private let enqueueRestart: (DispatchQueue, @escaping @Sendable () -> Void) -> Void

    init(
        makeBrowser: @escaping (String) -> any BonjourBrowsing = { type in
            NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
        },
        enqueueRestart: @escaping (DispatchQueue, @escaping @Sendable () -> Void) -> Void = { queue, restart in
            queue.asyncAfter(deadline: .now() + BonjourServiceMonitor.policyDeniedRestartInterval, execute: restart)
        }
    ) {
        self.makeBrowser = makeBrowser
        self.enqueueRestart = enqueueRestart
    }

    private var browsers: [String: any BonjourBrowsing] = [:]
    private var started = false
    /// Types whose browser is waiting on a Local Network policy denial.
    /// macOS does not always move a denied browser to `.ready` after the user
    /// fixes the permission, so these are torn down and recreated on a timer.
    private var policyDeniedTypes: Set<String> = []
    private var restartScheduledTypes: Set<String> = []
    nonisolated static let policyDeniedRestartInterval: TimeInterval = 60
    /// `kDNSServiceErr_PolicyDenied`: the Local Network privacy denial.
    nonisolated static let policyDeniedErrorCode: Int32 = -65570
    /// Types whose browser hit `.failed`. While any browser is down the
    /// monitor reports unavailable so callers use the legacy dns-sd sweep —
    /// a partial view would silently hide, say, pairable phones from the QR
    /// flow.
    private var failedTypes: Set<String> = []
    private var unavailableTypes: Set<String> = []
    /// Types whose browser is currently `.ready`. A browser that is merely
    /// `.waiting` — which is exactly what a denied Local Network permission
    /// looks like — reports no services at all, and treating that as "nothing
    /// is advertised" made discovery look permanently stuck with no fallback.
    /// Anything short of ready for every type is therefore unavailable, so
    /// callers drop to the legacy dns-sd sweep until the browsers recover.
    private var readyTypes: Set<String> = []
    private var servicesByType: [String: Set<String>] = [:]
    /// The last answer macOS gave. Losing Wi-Fi is not an answer about the
    /// permission, so only a running or a refused search changes it.
    private var access: LocalNetworkAccess = .checking
    private var accessObserver: (@Sendable () -> Void)?

    var localNetworkAccess: LocalNetworkAccess {
        lock.withLock { access }
    }

    /// Called on any thread after `localNetworkAccess` changes.
    func observeLocalNetworkAccess(_ observer: @escaping @Sendable () -> Void) {
        lock.withLock { accessObserver = observer }
    }

    /// Call with `lock` held. Returns the observer to call after unlocking.
    private func recordAccess(_ newValue: LocalNetworkAccess) -> (@Sendable () -> Void)? {
        guard access != newValue else { return nil }
        access = newValue
        return accessObserver
    }

    /// Asks macOS again now instead of waiting for the next timed restart.
    /// There is no deadline: the answer arrives through the observer.
    func recheckLocalNetworkAccess(refreshAll: Bool = false) {
        if startIfNeeded() { return }
        queue.async { [weak self] in
            guard let self else { return }
            let waiting = self.lock.withLock {
                Self.serviceTypes.filter {
                    refreshAll || self.unavailableTypes.contains($0)
                }
            }
            waiting.forEach(self.restartBrowser)
        }
    }

    /// Whether the browser set can be trusted to answer for *all* service
    /// types. Split out from `currentServices()` so the rule is testable
    /// without standing up real `NWBrowser`s.
    nonisolated static func isAvailable(readyTypes: Set<String>, failedTypes: Set<String>) -> Bool {
        failedTypes.isEmpty && Set(serviceTypes).isSubset(of: readyTypes)
    }

    /// The currently-advertised adb services, or nil when the monitor can't
    /// provide a trustworthy answer (a browser failed, or hasn't come up) and
    /// the caller should fall back to the legacy sweep. Starts the browsers on
    /// first call.
    func currentServices() -> [ADBController.DNSService]? {
        guard case .available(let services) = serviceSnapshot() else { return nil }
        return services
    }

    /// Distinguishes ordinary browser warm-up from an actual unavailable
    /// browser. Callers can wait for the event-driven result during warm-up
    /// instead of blocking on several legacy dns-sd subprocesses.
    func serviceSnapshot() -> ServiceSnapshot {
        startIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        if Self.isAvailable(readyTypes: readyTypes, failedTypes: failedTypes) {
            let services = servicesByType
            .flatMap { type, names in
                names.map { ADBController.DNSService(instance: $0, serviceType: type) }
            }
            .sorted { ($0.instance, $0.serviceType) < ($1.instance, $1.serviceType) }
            return .available(services)
        }
        return failedTypes.isEmpty && unavailableTypes.isEmpty ? .warming : .unavailable
    }

    /// True while any browser is blocked by the Local Network privacy check.
    /// Discovery then slows its `dns-sd` fallback instead of spawning it on
    /// every poll.
    var isPolicyDenied: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !policyDeniedTypes.isEmpty
    }

    nonisolated static func isPolicyDenial(_ error: NWError) -> Bool {
        if case .dns(let code) = error {
            return code == policyDeniedErrorCode
        }
        return false
    }

    @discardableResult
    private func startIfNeeded() -> Bool {
        lock.lock()
        if started {
            lock.unlock()
            return false
        }
        started = true
        lock.unlock()

        for type in Self.serviceTypes {
            startBrowser(type: type)
        }
        return true
    }

    private func startBrowser(type: String) {
        let browser = makeBrowser(type)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let browser else { return }
            self?.apply(results: results, forType: type, browser: browser)
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self else { return }
            self.lock.lock()
            // A replaced browser's late callbacks must not touch current state.
            guard let browser, self.browsers[type] === browser else {
                self.lock.unlock()
                return
            }
            switch state {
            case .failed(let error):
                self.failedTypes.insert(type)
                self.unavailableTypes.insert(type)
                self.readyTypes.remove(type)
                let changed = self.recordUnavailable(type: type, error: error)
                self.lock.unlock()
                changed?()
                ADBController.notifyDiscoveryObservers()
                self.scheduleRestart(type: type)
                Logger.log("Bonjour monitor browser failed type=\(type) error=\(error)")
            case .ready:
                let recovered = self.policyDeniedTypes.remove(type) != nil
                self.failedTypes.remove(type)
                self.unavailableTypes.remove(type)
                self.readyTypes.insert(type)
                // Other services becoming ready cannot clear a refusal.
                let accessChanged = self.policyDeniedTypes.isEmpty ? self.recordAccess(.allowed) : nil
                self.lock.unlock()
                accessChanged?()
                ADBController.notifyDiscoveryObservers()
                if recovered {
                    Logger.log("Bonjour monitor browser ready type=\(type) after Local Network denial")
                }
            case .waiting(let error):
                // Local Network denied, no interface, etc. The browser
                // still reports zero services, so stop claiming authority
                // and let the caller sweep instead of showing nothing.
                self.unavailableTypes.insert(type)
                self.readyTypes.remove(type)
                let denied = Self.isPolicyDenial(error)
                let accessChanged = self.recordUnavailable(type: type, error: error)
                self.lock.unlock()
                accessChanged?()
                ADBController.notifyDiscoveryObservers()
                Logger.log("Bonjour monitor browser waiting type=\(type) error=\(error)")
                if denied {
                    self.scheduleRestart(type: type)
                    LocalNetworkDenialReporter.report(source: "Bonjour")
                }
            case .cancelled:
                self.unavailableTypes.insert(type)
                self.readyTypes.remove(type)
                self.lock.unlock()
                ADBController.notifyDiscoveryObservers()
            default:
                self.lock.unlock()
            }
        }
        lock.lock()
        browsers[type] = browser
        lock.unlock()
        browser.start(queue: queue)
    }

    /// Called with the lock held. Losing the interface preserves a previous
    /// decision. Only policy denials can produce a settings warning.
    private func recordUnavailable(type: String, error: NWError) -> (@Sendable () -> Void)? {
        if Self.isPolicyDenial(error) {
            policyDeniedTypes.insert(type)
            return recordAccess(.blocked)
        }
        return access == .checking ? recordAccess(.unavailable) : nil
    }

    private func scheduleRestart(type: String) {
        lock.lock()
        guard !restartScheduledTypes.contains(type) else {
            lock.unlock()
            return
        }
        restartScheduledTypes.insert(type)
        lock.unlock()
        enqueueRestart(queue) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.restartScheduledTypes.remove(type)
            let needsRestart = self.policyDeniedTypes.contains(type) || self.failedTypes.contains(type)
            self.lock.unlock()
            guard needsRestart else { return }
            self.restartBrowser(type: type)
        }
    }

    /// Runs on `queue`, so two restarts never overlap.
    private func restartBrowser(type: String) {
        lock.lock()
        let old = browsers.removeValue(forKey: type)
        readyTypes.remove(type)
        servicesByType.removeValue(forKey: type)
        lock.unlock()
        old?.cancel()
        startBrowser(type: type)
    }

    private func apply(results: Set<NWBrowser.Result>, forType type: String, browser: any BonjourBrowsing) {
        let names = Set(results.compactMap { result -> String? in
            guard case let .service(name, _, _, _) = result.endpoint else { return nil }
            return name
        })
        apply(names: names, forType: type, browser: browser)
    }

    func apply(names: Set<String>, forType type: String, browser: any BonjourBrowsing) {
        lock.lock()
        guard browsers[type] === browser else {
            lock.unlock()
            return
        }
        let changed = servicesByType[type] != names
        servicesByType[type] = names
        lock.unlock()
        if changed {
            ADBController.notifyDiscoveryObservers()
        }
    }
}
