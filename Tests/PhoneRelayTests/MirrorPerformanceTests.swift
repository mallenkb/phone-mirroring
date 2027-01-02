import CoreMedia
import XCTest
@testable import PhoneRelay

final class MirrorPerformanceTests: XCTestCase {
    func testNonzeroDataIndicesAndAdjacentAnnexBPrefixes() {
        var input = Data(repeating: 9, count: 100)
        input.append(contentsOf: [0,0,1,0,0,0,1,65,1,2,0,0,1,66,0,0,1])
        input.removeFirst(100)
        XCTAssertEqual(MirrorVideoDecoder.extractAnnexBNALUnits(input), [Data([65,1,2]), Data([66])])
    }

    func testWiFiNeedsBothFormatsAndImprovementToRecommendHEVC() {
        var tuning = MirrorTuning()
        tuning.observe(codec: .h264, lateFraction: 0.12)
        XCTAssertFalse(tuning.prefersHEVC)
        XCTAssertEqual(tuning.limits(mbps: 8, size: 1600, constrained: false).mbps, 6)
        tuning.observe(codec: .h265, lateFraction: 0.01)
        XCTAssertTrue(tuning.prefersHEVC)
        tuning.observe(codec: .h265, lateFraction: 0.08)
        XCTAssertFalse(tuning.prefersHEVC)
        XCTAssertEqual(tuning.limits(mbps: 8, size: 1600, constrained: false).size, 1280)
        for _ in 0..<4 { tuning.observe(codec: .h264, lateFraction: 0) }
        XCTAssertEqual(tuning.reduction, 0)
        XCTAssertEqual(tuning.limits(mbps: 2, size: 1080, constrained: true).size, 1080)
    }

    func testLongDragReusesLayersWithoutOverlappingAnimations() {
        let events = (0..<10_000).map {
            AppModel.ScreenRecordingTouchTimelineEvent(normalizedX: 0.2, normalizedY: 0.3,
                                                       seconds: Double($0) * 0.061, intensity: 0.7)
        }
        let lanes = AppModel.touchLanes(events)
        XCTAssertEqual(lanes.count, 7)
        XCTAssertEqual(lanes.reduce(0) { $0 + $1.count }, events.count)
        for lane in lanes {
            for (left, right) in zip(lane, lane.dropFirst()) {
                XCTAssertGreaterThan(right.seconds - left.seconds, 0.42)
            }
        }
    }

    @MainActor
    func testDeliveryResyncsAfterOverflowAndResume() throws {
        var sample: CMSampleBuffer?
        let bytes = Data([0,0,1,65,1])
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
            blockLength: bytes.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block), noErr)
        let buffer = try XCTUnwrap(block)
        var size = bytes.count
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: nil, dataBuffer: buffer, formatDescription: nil,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), noErr)
        let frame = try XCTUnwrap(sample)
        let queue = MirrorFrameDelivery { }
        queue.submit(frame, key: true)
        for _ in 0..<1000 { queue.submit(frame, key: false) }
        let overflow = try XCTUnwrap(queue.take())
        XCTAssertTrue(overflow.frames.isEmpty)
        XCTAssertTrue(overflow.needsReset)
        queue.submit(frame, key: false)
        XCTAssertTrue(try XCTUnwrap(queue.take()).frames.isEmpty)
        queue.submit(frame, key: true)
        queue.submit(frame, key: false)
        XCTAssertEqual(try XCTUnwrap(queue.take()).frames.map(\.key), [true,false])
        queue.setSuspended(true)
        queue.submit(frame, key: true)
        queue.setSuspended(false)
        let resume = try XCTUnwrap(queue.take())
        XCTAssertTrue(resume.frames.isEmpty)
        XCTAssertTrue(resume.needsReset)
        queue.stop()
        XCTAssertNil(queue.take())
    }
}
