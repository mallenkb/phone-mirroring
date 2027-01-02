import Foundation
import CoreMedia

/// One ordered handoff from the stream queue. Keep the latest geometry even
/// when a burst forces us to discard a chain of interdependent pictures.
final class MirrorFrameDelivery: @unchecked Sendable {
    struct Frame {
        let sample: CMSampleBuffer
        let key: Bool
        let arrival: TimeInterval
    }
    struct Batch {
        var header: ScrcpyVideoStream.StreamHeader?
        var size: (UInt32, UInt32)?
        var frames: [Frame] = []
        var needsReset = false
        var bytes = 0
    }
    private let lock = NSLock()
    private let signal = DispatchSource.makeUserDataAddSource(queue: .main)
    private var pending = Batch()
    private var suspended = false
    private var needsKey = false
    private var stopped = false
    private var lastReset = -Double.infinity
    private var received = 0
    private var discarded = 0
    private var peak = 0
    private var previousPTS: UInt64?
    private var previousArrival: TimeInterval = 0
    private var jitterEvents = 0

    // Compare intervals, never absolute timestamps from different clocks.
    func observePacket(pts: UInt64?) {
        guard let pts else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            defer { previousPTS = pts; previousArrival = now }
            guard let previousPTS, pts > previousPTS, pts - previousPTS < 200_000 else { return }
            if now - previousArrival > Double(pts - previousPTS) / 1_000_000 + 0.025 {
                jitterEvents += 1
            }
        }
    }
    struct Counters {
        var frames = 0
        var skipped = 0
        var deliveries = 0
        var queueTime: TimeInterval = 0
    }
    private var totalWait: TimeInterval = 0
    var counters: Counters {
        lock.withLock {
            Counters(frames: received, skipped: discarded, deliveries: batches, queueTime: totalWait)
        }
    }

    private var delayed = 0
    private var batches = 0
    private var worst: TimeInterval = 0
    private static let capacity = 4

    init(ready: @escaping @MainActor () -> Void) {
        signal.setEventHandler { MainActor.assumeIsolated { ready() } }
        signal.resume()
    }

    func header(_ value: ScrcpyVideoStream.StreamHeader) {
        lock.withLock { pending.header = value }
        signal.add(data: 1)
    }

    func resize(_ w: UInt32, _ h: UInt32) {
        lock.withLock {
            discarded += pending.frames.count
            pending.frames.removeAll()
            pending.bytes = 0
            pending.size = (w,h)
            needsKey = true
        }
        signal.add(data: 1)
    }

    func submit(_ sample: CMSampleBuffer, key: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let notify = lock.withLock { () -> Bool in
            guard !stopped, !suspended else { return false }
            received += 1
            let size = CMSampleBufferGetTotalSampleSize(sample)
            if pending.frames.count >= Self.capacity || key ||
                (!pending.frames.isEmpty && pending.bytes + size > 8 * 1024 * 1024) {
                discarded += pending.frames.count
                pending.frames.removeAll(keepingCapacity: true)
                pending.bytes = 0
                needsKey = true
            }
            if needsKey && !key {
                discarded += 1
                guard now - lastReset > 2 else { return false }
                pending.needsReset = true
                lastReset = now
                return true
            }
            needsKey = false
            pending.needsReset = false
            pending.bytes += size
            pending.frames.append(Frame(sample: sample, key: key, arrival: now))
            peak = max(peak, pending.frames.count)
            return pending.frames.count == 1
        }
        if notify { signal.add(data: 1) }
    }

    func take() -> Batch? {
        lock.withLock {
            guard !stopped else { return nil }
            defer { pending = Batch() }
            if let latest = pending.frames.last {
                let wait = ProcessInfo.processInfo.systemUptime - latest.arrival
                totalWait += wait
                worst = max(worst, wait)
                if wait > 0.025 { delayed += 1 }
                batches += 1
            }
            return pending
        }
    }

    func setSuspended(_ value: Bool) {
        let wake = lock.withLock { () -> Bool in
            guard !stopped, suspended != value else { return false }
            suspended = value
            previousPTS = nil
            pending.frames.removeAll()
            pending.bytes = 0
            needsKey = true
            pending.needsReset = !value
            if !value { lastReset = ProcessInfo.processInfo.systemUptime }
            return !value
        }
        if wake { signal.add(data: 1) }
    }

    var acceptsVideo: Bool { lock.withLock { !suspended && !stopped } }

    func stop() {
        lock.withLock {
            stopped = true
            pending = Batch()
        }
        signal.cancel()
    }

    var summary: (text: String, lateFraction: Double?) {
        lock.withLock {
            ("samples=\(received) batches=\(batches) peakQueue=\(peak) jitter=\(jitterEvents) skipped=\(discarded) delayed=\(delayed) worstQueueMs=\(Int(worst * 1000))",
             received >= 300 ? Double(max(jitterEvents, delayed, discarded)) / Double(received) : nil)
        }
    }

    deinit { signal.cancel() }
}
