import Foundation
import CoreMedia
import VideoToolbox

/// Converts the Annex-B H.264 or H.265 packets scrcpy emits into
/// `CMSampleBuffer`s ready for `AVSampleBufferDisplayLayer`.
///
/// scrcpy's Android MediaCodec produces Annex-B byte streams: NAL units
/// separated by either 3- or 4-byte start codes (`0x000001` / `0x00000001`).
/// VideoToolbox / AVSampleBufferDisplayLayer want the AVCC/HVCC variant — each
/// NAL prefixed with its 4-byte big-endian length. We swap start codes for
/// length prefixes, build a `CMVideoFormatDescription` from the parameter sets
/// found in the scrcpy "config" packet, then wrap every subsequent NAL
/// burst in a `CMSampleBuffer`.
///
/// The codec is fixed for the decoder's lifetime: `feed` runs on the stream
/// queue, and a session never changes format once it has started.
final class MirrorVideoDecoder {
    /// Delivers a compressed sample plus whether it's a keyframe (IDR), so the
    /// renderer can resync on a keyframe after a display-layer flush.
    typealias SampleHandler = (CMSampleBuffer, Bool) -> Void

    let codec: MirrorVideoCodec
    private var formatDescription: CMVideoFormatDescription?
    /// Latest parameter sets (SPS/PPS, plus VPS for H.265) by NAL type.
    private var parameterSets: [UInt8: Data] = [:]
    private var pendingConfigNALUnits: [Data] = []
    private var totalSampleCount = 0

    var onSample: SampleHandler?

    init(codec: MirrorVideoCodec) {
        self.codec = codec
    }

    /// Feed a scrcpy packet. Config packets refresh parameter sets; media packets
    /// produce a sample buffer.
    func feed(_ packet: ScrcpyVideoStream.VideoPacket) {
        let data = packet.payload
        let ranges = Self.nalRanges(data)
        var slices: [Range<Int>] = []
        var changed = false
        if packet.isConfig { pendingConfigNALUnits.removeAll(keepingCapacity: true) }
        for range in ranges {
            let type = codec.nalType(firstByte: data[range.lowerBound])
            if codec.parameterSetTypes.contains(type) {
                let set = Data(data[range])
                if parameterSets[type] != set {
                    parameterSets[type] = set
                    changed = true
                }
            } else if packet.isConfig {
                pendingConfigNALUnits.append(Data(data[range]))
            } else {
                slices.append(range)
            }
        }
        if changed || formatDescription == nil { rebuildFormatDescription() }
        guard !packet.isConfig else { return }
        let prefix = pendingConfigNALUnits
        pendingConfigNALUnits = []
        guard !slices.isEmpty || !prefix.isEmpty, let formatDescription,
              let sample = buildSampleBuffer(data, prefix: prefix, slices: slices,
                                             isKeyFrame: packet.isKeyFrame,
                                             format: formatDescription) else { return }
        totalSampleCount += 1
        // First few frames for startup visibility, then a periodic heartbeat so
        // we can confirm the stream is still flowing without spamming the log.
        if totalSampleCount <= 3 || totalSampleCount % 120 == 0 {
            Logger.log("\(codec.title) sample created #\(totalSampleCount) size=\(packet.payload.count) key=\(packet.isKeyFrame)")
        }
        onSample?(sample, packet.isKeyFrame)
    }

    private func rebuildFormatDescription() {
        let sets = codec.parameterSetTypes.compactMap { parameterSets[$0] }
        guard sets.count == codec.parameterSetTypes.count else { return }
        let sizes = sets.map(\.count)
        var newFormat: CMVideoFormatDescription?
        let status = Data(sets.joined()).withUnsafeBytes { raw -> OSStatus in
            guard var next = raw.bindMemory(to: UInt8.self).baseAddress else {
                return kCMFormatDescriptionError_InvalidParameter
            }
            let pointers = sizes.map { size -> UnsafePointer<UInt8> in
                defer { next += size }
                return next
            }
            switch codec {
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat
                )
            case .h265:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &newFormat
                )
            }
        }
        if status == noErr {
            formatDescription = newFormat
            Logger.log("\(codec.title) format description ready")
        } else {
            Logger.log("\(codec.title) format description creation failed: \(status)")
        }
    }

    // Only parameter sets and out-of-band config survive feed(). Write the
    // remaining NALs directly into the final Core Media allocation.
    private func buildSampleBuffer(_ data: Data, prefix: [Data], slices: [Range<Int>],
                                   isKeyFrame: Bool, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let bufferSize = slices.reduce(0) { $0 + 4 + $1.count }
            + prefix.reduce(0) { $0 + 4 + $1.count }
        guard let memoryBlock = malloc(bufferSize) else { return nil }
        var cursor = memoryBlock
        func write(_ bytes: UnsafeRawPointer, count: Int) {
            var size = UInt32(count).bigEndian
            withUnsafeBytes(of: &size) { cursor.copyMemory(from: $0.baseAddress!, byteCount: 4) }
            cursor.advanced(by: 4).copyMemory(from: bytes, byteCount: count)
            cursor = cursor.advanced(by: 4 + count)
        }
        for nal in prefix {
            nal.withUnsafeBytes { write($0.baseAddress!, count: $0.count) }
        }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for range in slices {
                write(raw.baseAddress! + (range.lowerBound - data.startIndex), count: range.count)
            }
        }
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: memoryBlock,
            blockLength: bufferSize,
            blockAllocator: kCFAllocatorMalloc,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: bufferSize,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let blockBuffer else {
            free(memoryBlock)
            return nil
        }

        var sampleSizes = [bufferSize]
        var sample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSizes,
            sampleBufferOut: &sample
        )
        guard sampleStatus == noErr, let sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !isKeyFrame {
                CFDictionarySetValue(dict,
                                     Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }

        return sample
    }

    static func extractAnnexBNALUnits(_ data: Data) -> [Data] {
        nalRanges(data).map { Data(data[$0]) }
    }

    // Search for the terminal 01, then recognize both Annex-B prefix lengths.
    private static func nalRanges(_ data: Data) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        let offset = data.startIndex
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard raw.count >= 3, let base = raw.baseAddress else { return }
            var start: Int?
            var i = 2
            while i < raw.count, let one = memchr(base + i, 1, raw.count - i) {
                let end = base.distance(to: UnsafeRawPointer(one))
                i = end + 1
                guard raw[end - 1] == 0, raw[end - 2] == 0 else { continue }
                let longPrefix = end - 3 >= (start ?? 0) && raw[end - 3] == 0
                let boundary = end - (longPrefix ? 3 : 2)
                if let start, boundary > start { ranges.append((offset + start)..<(offset + boundary)) }
                start = i
            }
            if let start, start < raw.count { ranges.append((offset + start)..<data.endIndex) }
        }
        return ranges
    }
}
