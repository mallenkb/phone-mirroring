import Foundation
import CoreMedia

// Minimal dependencies keep both builds independent of the app and any devices.
enum Logger {
    static func log(_ text: String) {}
}

enum ScrcpyVideoStream {
    struct VideoPacket {
        var pts: UInt64?
        var isConfig: Bool
        var isKeyFrame: Bool
        var payload: Data
    }
}

let version = CommandLine.arguments[1]
for codec in [MirrorVideoCodec.h264, .h265] {
    let bytes = try Data(contentsOf: URL(fileURLWithPath: codec.rawValue))
    let units = MirrorVideoDecoder.extractAnnexBNALUnits(bytes)
    let prefix = Data([0, 0, 0, 1])
    var config = Data()
    var frames = [Data]()
    for unit in units {
        let type = codec.nalType(firstByte: unit.first!)
        if codec.parameterSetTypes.contains(type) {
            config.append(prefix)
            config.append(unit)
        } else if type == (codec == .h264 ? 9 : 35) {
            frames.append(prefix + unit)
        } else if !frames.isEmpty {
            frames[frames.count - 1].append(prefix)
            frames[frames.count - 1].append(unit)
        }
    }
    precondition(frames.count == 120)
    let decoder = MirrorVideoDecoder(codec: codec)
    var count = 0
    var output = Data()
    decoder.onSample = { sample, _ in
        if count < frames.count {
            let block = CMSampleBufferGetDataBuffer(sample)!
            let size = CMBlockBufferGetDataLength(block)
            var bytes = Data(count: size)
            let status = bytes.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
            }
            precondition(status == noErr)
            var length = UInt32(size).bigEndian
            withUnsafeBytes(of: &length) { output.append(contentsOf: $0) }
            output.append(bytes)
        }
        count += 1
    }
    decoder.feed(.init(pts: nil, isConfig: true, isKeyFrame: false, payload: config))
    func feedClip() {
        for (index, payload) in frames.enumerated() {
            decoder.feed(.init(pts: 0, isConfig: false, isKeyFrame: index == 0, payload: payload))
        }
    }
    feedClip()
    precondition(count == frames.count)
    try output.write(to: URL(fileURLWithPath: "\(version)-\(codec.rawValue).bin"))
    var times = [Double]()
    for _ in 0..<11 {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<10 { feedClip() }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        times.append(Double(elapsed) / Double(frames.count * 10) / 1000)
    }
    precondition(count == 111 * frames.count)
    print(version, codec, "median us per compressed sample", times.sorted()[5])
}
