import XCTest
import Network
@testable import PhoneRelay

final class MirrorAuditRegressionTests: XCTestCase {
    // Exercise the real startup and idle thresholds during a full audit.
    private var fullTiming: Bool {
        ProcessInfo.processInfo.environment["PHONERELAY_MIRROR_AUDIT_FULL"] == "1"
    }

    @MainActor
    func testMissingHeaderTimesOutAndDelayedHeaderGetsItsOwnDeadline() async throws {
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        let missing = MirrorSession(model: model, serial: nil)
        let delayed = MirrorSession(model: model, serial: nil)
        let started = Date()
        var missingEnded: TimeInterval?
        var delayedEnded: TimeInterval?
        missing.onSessionEnded = { _ in missingEnded = Date().timeIntervalSince(started) }
        delayed.onSessionEnded = { _ in delayedEnded = Date().timeIntervalSince(started) }
        missing.startFirstFrameDeadlineIfNeeded()
        delayed.startFirstFrameDeadlineIfNeeded()
        let headerDelay: TimeInterval = fullTiming ? 7 : 2
        try await Task.sleep(nanoseconds: UInt64(headerDelay * 1_000_000_000))
        XCTAssertNil(missingEnded)
        XCTAssertNil(delayedEnded)
        delayed.handleHeader(.init(deviceName: "Fixture", codecID: 0x68323634, width: 800, height: 600))
        try await Task.sleep(nanoseconds: UInt64((9 - headerDelay) * 1_000_000_000))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(missingEnded), 7.9)
        XCTAssertNil(delayedEnded)
        try await Task.sleep(nanoseconds: UInt64(headerDelay * 1_000_000_000))
        let ended = try XCTUnwrap(delayedEnded)
        XCTAssertGreaterThanOrEqual(ended, headerDelay + 7.9)
        print("Mirror deadlines: no header \(try XCTUnwrap(missingEnded))s, header at \(headerDelay)s ended at \(ended)s")
    }

    @MainActor
    func testInactiveTimerYieldsAndHonorsDisableAndActivation() async throws {
        let delay: TimeInterval = fullTiming ? MirrorSession.automaticScreenOffDelay : 0
        let deadline = Date().addingTimeInterval(delay)
        var enabled = true
        var active = false
        var checks = 0
        var powerChanges = 0
        func schedule() -> Task<Void, Never> {
            MirrorSession.idlePowerTask(
                deadline: { enabled ? deadline : nil },
                isActive: { checks += 1; return active },
                turnOff: { powerChanges += 1 }
            )
        }
        let cpuStart = clock()
        let initial = schedule()
        defer { initial.cancel() }
        try await Task.sleep(nanoseconds: UInt64((delay + 1.2) * 1_000_000_000))
        let cpu = Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC)
        print("Inactive timer: \(delay + 1.2)s elapsed, \(cpu)s process CPU, \(checks) checks, \(powerChanges) screen-off requests")
        XCTAssertTrue((1...4).contains(checks))
        XCTAssertEqual(powerChanges, 0)
        enabled = false
        active = true
        await initial.value
        XCTAssertEqual(powerChanges, 0)
        enabled = true
        let resumed = schedule()
        await resumed.value
        XCTAssertEqual(powerChanges, 1)
        let canceled = schedule()
        canceled.cancel()
        await canceled.value
        XCTAssertEqual(powerChanges, 1)
    }

#if DEBUG
    func testListenerFailureThenRetryOnSamePort() throws {
        let occupied = ScrcpyVideoStream(port: 0)
        defer { occupied.stop() }
        let bound = expectation(description: "Port reservation ready")
        let released = expectation(description: "Port reservation released")
        var boundPort: UInt16?
        occupied.onListeningForTesting = { boundPort = $0; bound.fulfill() }
        occupied.onListenerCancelledForTesting = { released.fulfill() }
        try occupied.start()
        wait(for: [bound], timeout: 3)
        let port = try XCTUnwrap(boundPort)
        let first = ScrcpyVideoStream(port: port)
        defer { first.stop() }
        let failed = expectation(description: "Listener reports port in use")
        first.onError = { error in
            XCTAssertEqual(error as? NWError, .posix(.EADDRINUSE))
            failed.fulfill()
        }
        try first.start()
        wait(for: [failed], timeout: 3)
        first.stop()
        occupied.stop()
        // NWListener releases its port asynchronously after cancel().
        wait(for: [released], timeout: 3)

        let retry = ScrcpyVideoStream(port: port)
        defer { retry.stop() }
        let ready = expectation(description: "Listener retries on released port")
        retry.onListeningForTesting = { newPort in
            XCTAssertEqual(newPort, port)
            ready.fulfill()
        }
        retry.onError = { XCTFail("Retry failed: \($0)") }
        try retry.start()
        wait(for: [ready], timeout: 3)
    }

    func testVideoContinuesAfterDisabledAudioEOF() throws {
        let stream = ScrcpyVideoStream(port: 0, expectsAudio: true)
        let ready = expectation(description: "Listening on ephemeral port")
        let header = expectation(description: "Video connected")
        let audioDone = expectation(description: "Audio socket closed after disable marker")
        let frame = expectation(description: "Received video after audio shutdown")
        var boundPort: UInt16?
        stream.onListeningForTesting = { port in boundPort = port; ready.fulfill() }
        stream.onHeader = { _ in header.fulfill() }
        stream.onDisabledAudioClosedForTesting = { audioDone.fulfill() }
        stream.onPacket = { packet in
            XCTAssertEqual(packet.payload, Data([0x65]))
            frame.fulfill()
        }
        stream.onError = { XCTFail("Stream error: \($0)") }
        try stream.start()
        wait(for: [ready], timeout: 3)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: XCTUnwrap(boundPort)))
        let video = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let audio = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer {
            stream.stop()
            video.cancel()
            audio.cancel()
        }
        video.start(queue: .global())
        var metadata = Data(repeating: 0, count: 64)
        metadata.append(contentsOf: [0x68,0x32,0x36,0x34, 0x80,0,0,0, 0,0,3,32, 0,0,2,88])
        video.send(content: metadata, completion: .contentProcessed { XCTAssertNil($0) })
        wait(for: [header], timeout: 3)
        audio.start(queue: .global())
        audio.send(content: Data(repeating: 0, count: 4), contentContext: .finalMessage,
                   isComplete: true, completion: .contentProcessed { XCTAssertNil($0) })
        wait(for: [audioDone], timeout: 3)
        video.send(content: Data([0,0,0,0,0,0,0,1, 0,0,0,1, 0x65]),
                   completion: .contentProcessed { XCTAssertNil($0) })
        wait(for: [frame], timeout: 3)
    }
#endif
}
