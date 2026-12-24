import CoreMedia
import VideoToolbox
import XCTest
@testable import PhoneRelay

final class MirrorVideoFormatTests: XCTestCase {
    // MARK: - Choosing a format

    func testAutomaticStaysOnH264UntilTheWiFiRuleIsTurnedOn() {
        let capable = MirrorVideoPhoneSupport(h265Encoder: .hardware)
        XCTAssertFalse(MirrorVideoFormat.automaticUsesH265OverWiFi)
        for wireless in [true, false] {
            XCTAssertFalse(MirrorVideoFormat.automatic.needsPhoneSupport(isWireless: wireless))
            XCTAssertEqual(
                MirrorVideoFormat.automatic.codec(isWireless: wireless, phone: capable, macHasH265Hardware: true),
                .h264
            )
        }
    }

    func testAutomaticRuleNeedsWiFiAndHardwareOnBothSides() {
        func codec(
            wireless: Bool = true,
            encoder: MirrorVideoPhoneSupport.Encoder? = .hardware,
            failed: Bool = false,
            mac: Bool = true
        ) -> MirrorVideoCodec {
            MirrorVideoFormat.automatic.codec(
                isWireless: wireless,
                phone: .init(h265Encoder: encoder, h265Failed: failed),
                macHasH265Hardware: mac,
                automaticUsesH265OverWiFi: true
            )
        }
        XCTAssertEqual(codec(), .h265)
        XCTAssertEqual(codec(wireless: false), .h264)
        XCTAssertEqual(codec(encoder: .software), .h264)
        XCTAssertEqual(codec(encoder: .unavailable), .h264)
        XCTAssertEqual(codec(encoder: nil), .h264)
        XCTAssertEqual(codec(mac: false), .h264)
        XCTAssertEqual(codec(failed: true), .h264)
    }

    func testExplicitChoiceIsFollowedUnlessThePhoneCannotDoIt() {
        func codec(_ format: MirrorVideoFormat, _ phone: MirrorVideoPhoneSupport) -> MirrorVideoCodec {
            format.codec(isWireless: false, phone: phone, macHasH265Hardware: false)
        }
        XCTAssertEqual(codec(.h264, .init(h265Encoder: .hardware)), .h264)
        XCTAssertEqual(codec(.h265, .init(h265Encoder: .hardware)), .h265)
        XCTAssertEqual(codec(.h265, .init(h265Encoder: .software)), .h265)
        XCTAssertEqual(codec(.h265, .init()), .h265)
        XCTAssertEqual(codec(.h265, .init(h265Encoder: .unavailable)), .h264)
        XCTAssertEqual(codec(.h265, .init(h265Encoder: .hardware, h265Failed: true)), .h264)
    }

    // MARK: - Reading the phone's answer

    func testEncoderListParsing() {
        let h264 = "    --video-codec=h264 --video-encoder=c2.qti.avc.encoder     (hw) [vendor]"
        let hardware = "    --video-codec=h265 --video-encoder=c2.qti.hevc.encoder    (hw) [vendor]"
        let software = "    --video-codec=h265 --video-encoder=c2.android.hevc.encoder    (sw)"
        func parse(_ lines: String...) -> MirrorVideoPhoneSupport.Encoder? {
            MirrorVideoPhoneSupport.h265Encoder(inEncoderList: lines.joined(separator: "\n"))
        }
        let title = "List of video encoders:"
        XCTAssertEqual(parse(title, h264, hardware, software), .hardware)
        XCTAssertEqual(parse(title, h264, software), .software)
        XCTAssertEqual(parse(title, h264), .unavailable)
        XCTAssertNil(parse("error: device offline"))
        XCTAssertNil(parse(""))
    }

    func testEncoderQueryKeepsTheServerFileAndMatchesItsVersion() {
        let arguments = ScrcpyServerHost.listEncodersArguments
        XCTAssertTrue(arguments.contains("list_encoders=true"))
        XCTAssertTrue(arguments.contains("cleanup=false"))
        XCTAssertTrue(arguments.contains(ScrcpyServerHost.serverVersion))
    }

    func testOnlyEncoderErrorsCountAsAFormatFailure() {
        XCTAssertTrue(ScrcpyServerHost.isVideoEncoderFailure(
            output: "[server] ERROR: Could not create default video encoder for h265"
        ))
        XCTAssertTrue(ScrcpyServerHost.isVideoEncoderFailure(
            output: "[server] ERROR: Capture/encoding error: android.media.MediaCodec$CodecException: null"
        ))
        XCTAssertFalse(ScrcpyServerHost.isVideoEncoderFailure(output: "error: device offline"))
        XCTAssertFalse(ScrcpyServerHost.isVideoEncoderFailure(output: "stack corruption detected (-fstack-protector)"))
        XCTAssertFalse(ScrcpyServerHost.isVideoEncoderFailure(output: "[server] ERROR: Could not create audio encoder"))
    }

    func testServerIsAskedForTheChosenCodec() {
        var options = ScrcpyServerHost.Options(scid: 1, localPort: 1)
        XCTAssertTrue(ScrcpyServerHost.serverArguments(for: options).contains("video_codec=h264"))
        options.videoCodec = .h265
        XCTAssertTrue(ScrcpyServerHost.serverArguments(for: options).contains("video_codec=h265"))
    }

    // MARK: - Remembering

    func testPhoneSupportIsRememberedAndFailuresCanBeCleared() throws {
        let (store, cleanup) = try isolatedStore()
        defer { cleanup() }
        store["PHONE1"].h265Encoder = .hardware
        store["PHONE1"].h265Failed = true
        XCTAssertEqual(store["PHONE1"], .init(h265Encoder: .hardware, h265Failed: true))
        XCTAssertEqual(store["PHONE2"], .init())
        store.clearFailures()
        XCTAssertEqual(store["PHONE1"], .init(h265Encoder: .hardware, h265Failed: false))
    }

    func testPhoneIsAskedOnceAndOnlyWhenTheAnswerMatters() async throws {
        let (store, cleanup) = try isolatedStore()
        defer { cleanup() }
        let fake = try FakeADB(script: Self.phoneScript(encoderLine: "--video-codec=h265 --video-encoder=x (hw)"))
        defer { fake.cleanup() }

        let automatic = await MirrorVideoSelection.resolve(
            format: .automatic, serial: "TEST", isWireless: true, store: store
        )
        XCTAssertEqual(automatic, .init(codec: .h264, phoneID: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.log.path))

        for _ in 0..<2 {
            let chosen = await MirrorVideoSelection.resolve(
                format: .h265, serial: "TEST", isWireless: false, store: store
            )
            XCTAssertEqual(chosen, .init(codec: .h265, phoneID: "HARDWARE1"))
        }
        let log = try String(contentsOf: fake.log, encoding: .utf8)
        XCTAssertEqual(log.components(separatedBy: "list_encoders=true").count - 1, 1)
    }

    // MARK: - Decoding real video

    func testDecodesRealVideoInBothFormats() throws {
        for codec in [MirrorVideoCodec.h264, .h265] {
            let packets = try VideoFixture.packets(codec: codec, frames: 5)
            let decoder = MirrorVideoDecoder(codec: codec)
            var samples: [(CMSampleBuffer, Bool)] = []
            decoder.onSample = { samples.append(($0, $1)) }
            packets.forEach(decoder.feed)

            XCTAssertEqual(samples.count, 5, codec.title)
            XCTAssertEqual(samples.map(\.1), [true, false, false, false, false], codec.title)
            let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(try XCTUnwrap(samples.first).0))
            XCTAssertEqual(
                CMFormatDescriptionGetMediaSubType(format),
                codec == .h265 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
            )
            let pictures = try VideoFixture.decode(samples.map(\.0))
            XCTAssertEqual(pictures.count, 5, codec.title)
            for picture in pictures {
                XCTAssertEqual(picture.width, VideoFixture.width)
                XCTAssertEqual(picture.height, VideoFixture.height)
                XCTAssertEqual(Double(picture.luma), Double(VideoFixture.luma), accuracy: 6, codec.title)
            }
        }
    }

    // MARK: - Falling back

    @MainActor
    func testH265StreamWithoutAPictureFailsSoonerAndIsRemembered() async throws {
        let (store, cleanup) = try isolatedStore()
        defer { cleanup() }
        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        let session = MirrorSession(model: model, serial: nil)
        session.videoSupportStore = store
        session.videoSelection = .init(codec: .h265, phoneID: "PHONE1")
        let ended = expectation(description: "session ended")
        session.onSessionEnded = { _ in ended.fulfill() }
        let started = Date()
        session.handleHeader(.init(deviceName: "Fixture", codecID: 0x68323635, width: 800, height: 600))
        await fulfillment(of: [ended], timeout: 7)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 3.9)
        XCTAssertTrue(session.didFailOnVideoFormat)
        XCTAssertTrue(store["PHONE1"].h265Failed)
    }

    /// The whole path: the phone advertises H.265, then refuses it.
    @MainActor
    func testRejectedH265RelaunchesWithH264() async throws {
        let fake = try FakeADB(script: Self.phoneScript(encoderLine: "--video-codec=h265 --video-encoder=x (hw)"))
        let setupFlag = ExplicitSetupFlagSnapshot()
        let defaults = UserDefaults.standard
        let savedFormat = defaults.object(forKey: MirrorVideoFormat.defaultsKey)
        let savedSupport = defaults.object(forKey: MirrorVideoSupportStore.defaultsKey)
        defer {
            defaults.set(savedFormat, forKey: MirrorVideoFormat.defaultsKey)
            defaults.set(savedSupport, forKey: MirrorVideoSupportStore.defaultsKey)
            setupFlag.restore()
            fake.cleanup()
        }
        setupFlag.clear()
        defaults.removeObject(forKey: MirrorVideoSupportStore.defaultsKey)
        defaults.set(MirrorVideoFormat.h265.rawValue, forKey: MirrorVideoFormat.defaultsKey)

        let model = AppModel(startBackgroundServices: false, pairedPhones: [])
        try XCTSkipIf(model.isFirstRunOnboardingActive, "Onboarding is on screen in this host")
        model.launchNativeMirror(serial: "TEST")
        func launches() -> [String] {
            ((try? String(contentsOf: fake.log, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init).filter { $0.contains("video_codec=") }
        }
        let deadline = Date().addingTimeInterval(10)
        while launches().count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let seen = launches()
        model.stopMirroring(suspendAutoConnect: true, reason: "test finished")
        XCTAssertEqual(seen.count, 2)
        XCTAssertTrue(seen.first?.contains("video_codec=h265") == true)
        XCTAssertTrue(seen.last?.contains("video_codec=h264") == true)
        XCTAssertTrue(MirrorVideoSupportStore()["HARDWARE1"].h265Failed)
    }

    // MARK: - Helpers

    private func isolatedStore() throws -> (MirrorVideoSupportStore, () -> Void) {
        let name = "PhoneRelayTests.video.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        return (MirrorVideoSupportStore(defaults: defaults), { defaults.removePersistentDomain(forName: name) })
    }

    /// A phone that lists the given encoder, refuses H.265 and accepts H.264.
    private static func phoneScript(encoderLine: String) -> String {
        """
        #!/bin/sh
        echo "$@" >> "$ADB_FAKE_LOG"
        case "$*" in
          *ro.serialno*) echo HARDWARE1 ;;
          *list_encoders=true*) echo "List of video encoders:"; echo "    \(encoderLine)" ;;
          *video_codec=h265*) echo "[server] ERROR: Could not create default video encoder for h265" >&2; exit 1 ;;
          *video_codec=h264*) exec sleep 5 ;;
        esac
        exit 0
        """
    }
}

/// Encodes a few flat grey frames with this Mac's encoder and repackages them
/// the way scrcpy sends them: one Annex-B config packet, then one per frame.
private enum VideoFixture {
    static let width = 320
    static let height = 640
    static let luma: UInt8 = 120

    struct Picture {
        var width: Int
        var height: Int
        var luma: UInt8
    }

    static func packets(codec: MirrorVideoCodec, frames: Int) throws -> [ScrcpyVideoStream.VideoPacket] {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == .h265 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created
        )
        guard status == noErr, let session = created else {
            throw XCTSkip("This Mac has no \(codec.title) encoder")
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)

        let lock = NSLock()
        var encoded: [CMSampleBuffer] = []
        for index in 0..<frames {
            let result = VTCompressionSessionEncodeFrame(
                session, imageBuffer: try greyFrame(),
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 60),
                duration: .invalid, frameProperties: nil, infoFlagsOut: nil
            ) { _, _, sample in
                guard let sample else { return }
                lock.withLock { encoded.append(sample) }
            }
            XCTAssertEqual(result, noErr)
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)

        let samples = lock.withLock { encoded }
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(try XCTUnwrap(samples.first)))
        let config = try parameterSets(format, codec: codec).reduce(into: Data()) { $0 += [0, 0, 0, 1] + $1 }
        var packets = [ScrcpyVideoStream.VideoPacket(pts: nil, isConfig: true, isKeyFrame: false, payload: config)]
        for (index, sample) in samples.enumerated() {
            packets.append(.init(
                pts: UInt64(index) * 16_667, isConfig: false, isKeyFrame: index == 0,
                payload: try annexB(sample)
            ))
        }
        return packets
    }

    static func decode(_ samples: [CMSampleBuffer]) throws -> [Picture] {
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(try XCTUnwrap(samples.first)))
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        var created: VTDecompressionSession?
        XCTAssertEqual(VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &created
        ), noErr)
        let session = try XCTUnwrap(created)
        defer { VTDecompressionSessionInvalidate(session) }
        var pictures: [Picture] = []
        for sample in samples {
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
                status, _, image, _, _ in
                guard status == noErr, let image else { return }
                CVPixelBufferLockBaseAddress(image, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return }
                let middle = CVPixelBufferGetBytesPerRowOfPlane(image, 0) * height / 2 + width / 2
                pictures.append(Picture(
                    width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image),
                    luma: base.load(fromByteOffset: middle, as: UInt8.self)
                ))
            }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return pictures
    }

    private static func greyFrame() throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created
        )
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for (plane, value) in [(0, Int32(luma)), (1, 128)] {
            memset(
                CVPixelBufferGetBaseAddressOfPlane(buffer, plane), value,
                CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            )
        }
        return buffer
    }

    private static func parameterSets(_ format: CMFormatDescription, codec: MirrorVideoCodec) throws -> [Data] {
        try codec.parameterSetTypes.indices.map { index in
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let read = codec == .h265
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
            XCTAssertEqual(read(format, index, &pointer, &size, nil, nil), noErr)
            return Data(bytes: try XCTUnwrap(pointer), count: size)
        }
    }

    private static func annexB(_ sample: CMSampleBuffer) throws -> Data {
        let bytes = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample)).dataBytes()
        var output = Data()
        var offset = 0
        while offset + 4 <= bytes.count {
            let length = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            output += [0, 0, 0, 1] + bytes[offset + 4..<offset + 4 + length]
            offset += 4 + length
        }
        return output
    }
}
