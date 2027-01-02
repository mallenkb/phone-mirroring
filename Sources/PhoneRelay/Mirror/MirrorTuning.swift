/// Learning stays in memory, scoped to one known phone and its Wi-Fi sessions.
struct MirrorTuning {
    static let showStatsKey = "MirrorQuality.showDeliveryStats"
    static let key = "MirrorQuality.adaptWireless"
    var reduction = 0
    var scores: [MirrorVideoCodec: Double] = [:]
    var cleanSessions = 0

    mutating func observe(codec: MirrorVideoCodec, lateFraction: Double) {
        scores[codec] = lateFraction
        if lateFraction > 0.05 {
            reduction = min(2, reduction + 1)
            cleanSessions = 0
        } else if lateFraction < 0.01 {
            cleanSessions += 1
            if cleanSessions >= 2 { reduction = max(0, reduction - 1); cleanSessions = 0 }
        } else {
            cleanSessions = 0
        }
    }

    // Only opt in to HEVC after a real comparison at this phone's settings.
    var prefersHEVC: Bool {
        guard let avc = scores[.h264], let hevc = scores[.h265] else { return false }
        return avc > 0.02 && hevc < avc / 2
    }

    func limits(mbps: Int, size: Int, constrained: Bool) -> (mbps: Int, size: Int) {
        let level = max(reduction, constrained ? 2 : 0)
        let target = level == 0 ? mbps : (level == 1 ? mbps * 3 / 4 : mbps / 2)
        return (max(1, target), level == 2 ? min(size, 1280) : size)
    }
}
