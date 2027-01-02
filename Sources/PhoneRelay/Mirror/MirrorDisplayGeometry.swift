import CoreGraphics
import Foundation

struct MirrorCornerRadii: Equatable, Sendable {
    var topLeft, topRight, bottomRight, bottomLeft: CGFloat

    static func uniform(_ radius: CGFloat) -> Self {
        Self(topLeft: radius, topRight: radius, bottomRight: radius, bottomLeft: radius)
    }

    /// A modest curve until the phone reports its display. Unlike Classic it
    /// keeps the same proportion in landscape and on different Mac displays.
    static func fallbackRadius(for size: CGSize) -> CGFloat {
        min(size.width, size.height) * 0.06
    }

    func scaled(by scale: CGFloat) -> Self {
        Self(topLeft: topLeft * scale, topRight: topRight * scale,
             bottomRight: bottomRight * scale, bottomLeft: bottomLeft * scale)
    }

    /// AppKit uses a bottom-left origin. Keep the same path elements even
    /// when a corner is square so the framed toolbar can animate between paths.
    func path(in rect: CGRect) -> CGPath {
        let limit = min(rect.width, rect.height) / 2
        let tl = min(topLeft, limit), tr = min(topRight, limit)
        let bl = min(bottomLeft, limit), br = min(bottomRight, limit)
        let x = rect.minX, y = rect.minY, w = rect.maxX, h = rect.maxY
        let k: CGFloat = 0.5522847498 // quarter-circle cubic control distance
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x + bl, y: y))
        path.addLine(to: CGPoint(x: w - br, y: y))
        path.addCurve(to: CGPoint(x: w, y: y + br),
                      control1: CGPoint(x: w - br * (1 - k), y: y), control2: CGPoint(x: w, y: y + br * (1 - k)))
        path.addLine(to: CGPoint(x: w, y: h - tr))
        path.addCurve(to: CGPoint(x: w - tr, y: h),
                      control1: CGPoint(x: w, y: h - tr * (1 - k)), control2: CGPoint(x: w - tr * (1 - k), y: h))
        path.addLine(to: CGPoint(x: x + tl, y: h))
        path.addCurve(to: CGPoint(x: x, y: h - tl),
                      control1: CGPoint(x: x + tl * (1 - k), y: h), control2: CGPoint(x: x, y: h - tl * (1 - k)))
        path.addLine(to: CGPoint(x: x, y: y + bl))
        path.addCurve(to: CGPoint(x: x + bl, y: y),
                      control1: CGPoint(x: x, y: y + bl * (1 - k)), control2: CGPoint(x: x + bl * (1 - k), y: y))
        path.closeSubpath()
        return path
    }
}

struct MirrorDisplayGeometry: Sendable {
    private struct Reading: Decodable {
        let size: CGSize
        let radii: [CGFloat]?
        let outline: [CGPoint]?
    }

    let size: CGSize
    let radii: MirrorCornerRadii
    let outline: [CGPoint]?

    static func parse(_ output: String) -> Self? {
        let prefix = "PR_DISPLAY "
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(prefix) }),
              line.utf8.count <= 32_768,
              let reading = try? JSONDecoder().decode(Reading.self, from: Data(line.dropFirst(prefix.count).utf8)),
              (1...32768).contains(reading.size.width), (1...32768).contains(reading.size.height) else { return nil }
        let size = reading.size
        let limit = min(size.width, size.height) / 2
        let outline = reading.outline.flatMap { validOutline($0, size: size) ? $0 : nil }
        let radii: MirrorCornerRadii
        if let r = reading.radii, r.count == 4, r.allSatisfy({ (0...limit).contains($0) }) {
            radii = MirrorCornerRadii(topLeft: r[0], topRight: r[1], bottomRight: r[2], bottomLeft: r[3])
        } else if let outline {
            // Only the surrounding toolbar needs a radius when we have a
            // complete outline. Estimate it from each corner's nearest point.
            func radius(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
                let distance = outline.map { hypot($0.x - x, $0.y - y) }.min() ?? 0
                return min(limit, distance / (sqrt(2) - 1))
            }
            radii = MirrorCornerRadii(topLeft: radius(0, 0), topRight: radius(size.width, 0),
                                     bottomRight: radius(size.width, size.height), bottomLeft: radius(0, size.height))
        } else {
            return nil
        }
        return Self(size: size, radii: radii, outline: outline)
    }

    /// Reject partial or malformed paths rather than masking out the video.
    private static func validOutline(_ points: [CGPoint], size: CGSize) -> Bool {
        guard (4...512).contains(points.count), var previous = points.last else { return false }
        var twiceArea: CGFloat = 0
        var bounds = CGRect.null
        for point in points {
            guard (0...size.width).contains(point.x), (0...size.height).contains(point.y) else { return false }
            bounds = bounds.union(CGRect(origin: point, size: .zero))
            twiceArea += previous.x * point.y - point.x * previous.y
            previous = point
        }
        let fraction = abs(twiceArea) / (2 * size.width * size.height)
        return bounds.width >= size.width - 2 && bounds.height >= size.height - 2
            && (0.75...1.0).contains(fraction)
    }

    func matches(stream: CGSize) -> Bool {
        // scrcpy downscales and rounds the encoder dimensions to multiples of 8.
        guard stream.width > 0, stream.height > 0 else { return false }
        let shortSideError = abs(stream.width * size.height - stream.height * size.width)
            / max(size.width, size.height)
        return shortSideError <= 8
    }

    /// Black pixels at each end of the stream. scrcpy rounds the encoder size
    /// down, then Android centres the whole display inside it, so one axis is
    /// left slightly short. Rounded up because a partly covered row is dark too.
    func letterbox(in stream: CGSize) -> CGSize {
        guard matches(stream: stream) else { return .zero }
        let scale = min(stream.width / size.width, stream.height / size.height)
        func bar(_ length: CGFloat, _ content: CGFloat) -> CGFloat {
            let spare = (length - content * scale) / 2
            return spare > 0.01 ? spare.rounded(.up) : 0
        }
        return CGSize(width: bar(stream.width, size.width), height: bar(stream.height, size.height))
    }

    func canReuse(for stream: CGSize) -> Bool {
        outline == nil && radii == .uniform(radii.topLeft) && matches(stream: stream)
    }

    func corners(in size: CGSize) -> MirrorCornerRadii {
        radii.scaled(by: min(size.width / self.size.width, size.height / self.size.height))
    }

    func path(in rect: CGRect) -> CGPath {
        guard let outline else { return corners(in: rect.size).path(in: rect) }
        let path = CGMutablePath()
        path.addLines(between: outline.map {
            CGPoint(x: rect.minX + $0.x / size.width * rect.width,
                    y: rect.maxY - $0.y / size.height * rect.height)
        })
        path.closeSubpath()
        return path
    }
}
