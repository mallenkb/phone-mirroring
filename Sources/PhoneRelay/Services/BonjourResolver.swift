import Darwin
import dnssd
import Foundation

/// Looks up the `host:port` behind an announced adb service.
///
/// `dns-sd -L` never exits by itself, so running it cost its whole one-second
/// time limit on every lookup. Port 5555 was always connected before the
/// encrypted service was known. This asks the same macOS service directly and
/// returns with its first answer.
enum BonjourResolver {
    enum Answer: Equatable {
        case address(String)
        /// Nothing answered in time.
        case noAnswer
        /// macOS refused the request.
        case failed
    }

    private final class Reply {
        var address: String?
        var failed = false
    }

    /// Blocks for at most `timeout`. Call it off the main thread.
    nonisolated static func resolve(
        instance: String,
        serviceType: String,
        timeout: TimeInterval = 1
    ) -> Answer {
        let reply = Reply()
        var service: DNSServiceRef?
        let started = DNSServiceResolve(
            &service, 0, 0, instance, serviceType, "local.",
            { _, _, _, error, _, host, port, _, _, context in
                guard let context else { return }
                let reply = Unmanaged<Reply>.fromOpaque(context).takeUnretainedValue()
                guard error == kDNSServiceErr_NoError, let host else {
                    reply.failed = true
                    return
                }
                reply.address = ADBController.normalizedDNSServiceAddress(
                    "\(String(cString: host)):\(UInt16(bigEndian: port))"
                )
            },
            Unmanaged.passUnretained(reply).toOpaque()
        )
        guard started == kDNSServiceErr_NoError, let service else { return .failed }
        defer { DNSServiceRefDeallocate(service) }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        return withExtendedLifetime(reply) {
            while reply.address == nil, !reply.failed {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { return .noAnswer }
                var socket = pollfd(fd: DNSServiceRefSockFD(service), events: Int16(POLLIN), revents: 0)
                let ready = poll(&socket, 1, Int32((deadline - now) / 1_000_000) + 1)
                if ready < 0, errno == EINTR { continue }
                guard ready > 0 else { return ready == 0 ? .noAnswer : .failed }
                guard DNSServiceProcessResult(service) == kDNSServiceErr_NoError else { return .failed }
            }
            return reply.address.map(Answer.address) ?? .failed
        }
    }
}
