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
    /// Delivers a decoded sample plus whether it's a keyframe (IDR), so the
    /// renderer can resync on a keyframe after a display-layer flush.
    typealias SampleHandler = (CMSampleBuffer, Bool) -> Void

    let codec: MirrorVideoCodec
    private var formatDescription: CMVideoFormatDescription?
    /// Latest parameter sets (SPS/PPS, plus VPS for H.265) by NAL type.
    private var parameterSets: [UInt8: Data] = [:]
    private var pendingConfigNALUnits: [Data] = []
    private var loggedPacketCount = 0
    private var totalSampleCount = 0

    var onSample: SampleHandler?

    init(codec: MirrorVideoCodec) {
        self.codec = codec
    }

    /// Feed a scrcpy packet. Config packets refresh parameter sets; media packets
    /// produce a sample buffer.
    func feed(_ packet: ScrcpyVideoStream.VideoPacket) {
        let nalUnits = Self.extractAnnexBNALUnits(packet.payload)
        if loggedPacketCount < 8 {
            loggedPacketCount += 1
            let firstBytes = packet.payload.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")
            Logger.log("\(codec.title) packet config=\(packet.isConfig) key=\(packet.isKeyFrame) bytes=\(packet.payload.count) nals=\(nalUnits.count) first=\(firstBytes)")
        }
        if packet.isConfig {
            pendingConfigNALUnits = nalUnits
            for nal in nalUnits {
                guard let first = nal.first else { continue }
                let nalType = codec.nalType(firstByte: first)
                if codec.parameterSetTypes.contains(nalType) {
                    parameterSets[nalType] = nal
                }
            }
            rebuildFormatDescription()
            return
        }

        // Some scrcpy builds prepend parameter sets to keyframes inline. Strip those
        // and refresh the format description if they differ.
        var slices: [Data] = []
        let mergedNALUnits: [Data]
        if pendingConfigNALUnits.isEmpty {
            mergedNALUnits = nalUnits
        } else {
            mergedNALUnits = pendingConfigNALUnits + nalUnits
            pendingConfigNALUnits = []
        }

        for nal in mergedNALUnits {
            guard let first = nal.first else { continue }
            let nalType = codec.nalType(firstByte: first)
            guard codec.parameterSetTypes.contains(nalType) else {
                slices.append(nal)
                continue
            }
            if parameterSets[nalType] != nal {
                parameterSets[nalType] = nal
                rebuildFormatDescription()
            }
        }
        guard !slices.isEmpty, let formatDescription else { return }
        guard let sample = buildSampleBuffer(slices: slices,
                                             isKeyFrame: packet.isKeyFrame,
                                             format: formatDescription) else {
            return
        }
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

    private func buildSampleBuffer(slices: [Data], isKeyFrame: Bool,
                                   format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var avcc = Data()
        avcc.reserveCapacity(slices.reduce(0) { $0 + 4 + $1.count })
        for slice in slices {
            var lenBE = UInt32(slice.count).bigEndian
            withUnsafeBytes(of: &lenBE) { raw in
                avcc.append(contentsOf: raw)
            }
            avcc.append(slice)
        }

        var blockBuffer: CMBlockBuffer?
        let bufferSize = avcc.count
        // Core Media takes ownership on success and frees with the block allocator.
        guard let memoryBlock = malloc(bufferSize) else { return nil }
        avcc.withUnsafeBytes { src in
            memoryBlock.copyMemory(from: src.baseAddress!, byteCount: bufferSize)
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

    /// Split an Annex-B byte stream into its constituent NAL units (start
    /// codes stripped). Handles both `0x00000001` and `0x000001` prefixes.
    static func extractAnnexBNALUnits(_ data: Data) -> [Data] {
        var nals: [Data] = []
        let count = data.count
        // Scan the packet in place rather than copying it into a `[UInt8]` first;
        // each retained NAL is still its own copy (unavoidable — they outlive the
        // packet), but the extra full-packet copy per frame is gone.
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var i = 0
            var lastStart = -1

            func startCodeLength(at idx: Int) -> Int {
                if idx + 3 < count && base[idx] == 0 && base[idx + 1] == 0
                    && base[idx + 2] == 0 && base[idx + 3] == 1 {
                    return 4
                }
                if idx + 2 < count && base[idx] == 0 && base[idx + 1] == 0
                    && base[idx + 2] == 1 {
                    return 3
                }
                return 0
            }

            while i < count {
                let codeLen = startCodeLength(at: i)
                if codeLen > 0 {
                    if lastStart >= 0, i > lastStart {
                        nals.append(Data(bytes: base + lastStart, count: i - lastStart))
                    }
                    i += codeLen
                    lastStart = i
                } else {
                    i += 1
                }
            }
            if lastStart >= 0 && lastStart < count {
                nals.append(Data(bytes: base + lastStart, count: count - lastStart))
            }
        }
        return nals
    }
}
