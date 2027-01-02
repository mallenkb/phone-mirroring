import Foundation
import VideoToolbox

/// A video format the phone can send and this app can show.
enum MirrorVideoCodec: String, Sendable {
    case h264
    case h265

    var title: String {
        switch self {
        case .h264: return "H.264"
        case .h265: return "H.265"
        }
    }

    /// NAL types needed to build a format description, in the order Core Media
    /// expects: SPS and PPS for H.264, with VPS first for H.265.
    var parameterSetTypes: [UInt8] {
        switch self {
        case .h264: return [7, 8]
        case .h265: return [32, 33, 34]
        }
    }

    func nalType(firstByte: UInt8) -> UInt8 {
        switch self {
        case .h264: return firstByte & 0x1F
        case .h265: return (firstByte >> 1) & 0x3F
        }
    }
}

/// The user's "Video format" setting.
enum MirrorVideoFormat: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case h264
    case h265

    static let defaultsKey = "MirrorQuality.videoFormat"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .h264: return "H.264"
        case .h265: return "H.265"
        }
    }

    /// Automatic stays on H.264 until H.265 has been compared on real phones.
    /// Turning this on makes Automatic use H.265 over Wi-Fi when both the phone
    /// and this Mac have hardware for it.
    static let automaticUsesH265OverWiFi = false

    /// False when H.264 is the answer whatever the phone supports, so ordinary
    /// launches never spend time asking.
    func needsPhoneSupport(
        isWireless: Bool,
        automaticUsesH265OverWiFi: Bool = Self.automaticUsesH265OverWiFi
    ) -> Bool {
        switch self {
        case .automatic: return automaticUsesH265OverWiFi && isWireless
        case .h264: return false
        case .h265: return true
        }
    }

    /// The format for one session. It is chosen once, at connection time.
    func codec(
        isWireless: Bool,
        phone: MirrorVideoPhoneSupport,
        macHasH265Hardware: Bool,
        automaticUsesH265OverWiFi: Bool = Self.automaticUsesH265OverWiFi
    ) -> MirrorVideoCodec {
        guard needsPhoneSupport(
            isWireless: isWireless,
            automaticUsesH265OverWiFi: automaticUsesH265OverWiFi
        ), !phone.h265Failed else { return .h264 }
        if self == .automatic {
            return phone.h265Encoder == .hardware && macHasH265Hardware ? .h265 : .h264
        }
        // An unanswered query still tries H.265: a failed start falls back.
        return phone.h265Encoder == .unavailable ? .h264 : .h265
    }
}

/// What is known about one phone's H.265 support.
struct MirrorVideoPhoneSupport: Codable, Equatable, Sendable {
    enum Encoder: String, Codable, Sendable {
        case unavailable
        case software
        case hardware
    }

    /// nil until the phone has answered.
    var h265Encoder: Encoder?
    /// H.265 was tried on this phone and no picture arrived.
    var h265Failed = false

    /// Reads scrcpy's `list_encoders` output. nil when it is not that list, so
    /// a failed query is never remembered as "no H.265".
    static func h265Encoder(inEncoderList output: String) -> Encoder? {
        guard output.contains("List of video encoders:") else { return nil }
        let lines = output.split(whereSeparator: \.isNewline)
            .filter { $0.contains("--video-codec=h265 ") }
        guard !lines.isEmpty else { return .unavailable }
        return lines.contains { $0.contains("(hw)") } ? .hardware : .software
    }
}

/// Remembers each phone's answer, keyed by hardware serial so USB and Wi-Fi
/// connections to the same phone share it.
struct MirrorVideoSupportStore {
    static let defaultsKey = "MirrorQuality.videoSupportByPhone"

    var defaults: UserDefaults = .standard

    subscript(phoneID: String) -> MirrorVideoPhoneSupport {
        get { all[phoneID] ?? MirrorVideoPhoneSupport() }
        nonmutating set {
            var updated = all
            updated[phoneID] = newValue
            save(updated)
        }
    }

    /// Choosing H.265 again in Settings gives every phone another try.
    func clearFailures() {
        save(all.mapValues { MirrorVideoPhoneSupport(h265Encoder: $0.h265Encoder) })
    }

    private var all: [String: MirrorVideoPhoneSupport] {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: MirrorVideoPhoneSupport].self, from: data)) ?? [:]
    }

    private func save(_ records: [String: MirrorVideoPhoneSupport]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// The format chosen for a session, and the phone to blame if it fails.
struct MirrorVideoSelection: Equatable, Sendable {
    var codec: MirrorVideoCodec = .h264
    var phoneID: String?

    static func resolve(
        format: MirrorVideoFormat,
        serial: String?,
        isWireless: Bool,
        store: MirrorVideoSupportStore,
        preferProvenHEVC: Bool = false
    ) async -> MirrorVideoSelection {
        let enableHEVC = MirrorVideoFormat.automaticUsesH265OverWiFi || preferProvenHEVC
        guard format.needsPhoneSupport(isWireless: isWireless, automaticUsesH265OverWiFi: enableHEVC) else { return MirrorVideoSelection() }
        // Without an identity a failure could not be remembered, and the
        // fallback would retry H.265 forever.
        guard let phoneID = await offMain({ hardwareSerial(serial: serial) }) else {
            Logger.log("Video format: could not identify the phone; using H.264")
            return MirrorVideoSelection()
        }
        var phone = store[phoneID]
        if phone.h265Encoder == nil, !phone.h265Failed {
            phone.h265Encoder = await offMain { queryH265Encoder(serial: serial) }
            if phone.h265Encoder != nil { store[phoneID] = phone }
        }
        let macHasHardware = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        let codec = format.codec(isWireless: isWireless, phone: phone, macHasH265Hardware: macHasHardware,
                                 automaticUsesH265OverWiFi: enableHEVC)
        Logger.log("Video format setting=\(format.rawValue) using=\(codec.rawValue) wireless=\(isWireless) phoneH265=\(phone.h265Encoder?.rawValue ?? "unknown") failedBefore=\(phone.h265Failed) macH265Hardware=\(macHasHardware)")
        return MirrorVideoSelection(codec: codec, phoneID: phoneID)
    }

    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    private static func hardwareSerial(serial: String?) -> String? {
        let result = Tooling.runResult(
            "adb",
            arguments: ScrcpyServerHost.adbBaseArguments(serial: serial) + ["shell", "getprop", "ro.serialno"],
            timeout: 4
        )
        let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, !value.isEmpty, !value.contains(where: \.isWhitespace) else { return nil }
        return value
    }

    private static func queryH265Encoder(serial: String?) -> MirrorVideoPhoneSupport.Encoder? {
        guard let serverPath = Tooling.scrcpyServerPath() else { return nil }
        let base = ScrcpyServerHost.adbBaseArguments(serial: serial)
        guard Tooling.runResult(
            "adb",
            arguments: base + ["push", serverPath, ScrcpyServerHost.devicePath],
            timeout: 30
        ).succeeded else { return nil }
        let result = Tooling.runResult("adb", arguments: base + ScrcpyServerHost.listEncodersArguments, timeout: 8)
        return MirrorVideoPhoneSupport.h265Encoder(inEncoderList: result.output)
    }
}

@MainActor
extension AppModel {
    /// Not `@Published` storage: AppModel.swift is at its size limit, so this
    /// publishes by hand.
    var mirrorVideoFormat: MirrorVideoFormat {
        get {
            UserDefaults.standard.string(forKey: MirrorVideoFormat.defaultsKey)
                .flatMap(MirrorVideoFormat.init(rawValue:)) ?? .automatic
        }
        set {
            guard newValue != mirrorVideoFormat else { return }
            objectWillChange.send()
            UserDefaults.standard.set(newValue.rawValue, forKey: MirrorVideoFormat.defaultsKey)
            if newValue == .h265 { MirrorVideoSupportStore().clearFailures() }
            scheduleMirrorSettingsRestart()
        }
    }

    var mirrorVideoFormatSummary: String {
        switch mirrorVideoFormat {
        case .automatic:
            if UserDefaults.standard.bool(forKey: MirrorTuning.key) {
                return "Uses H.264 unless past sessions on this phone show fewer delays with hardware H.265 over Wi-Fi."
            }
            return MirrorVideoFormat.automaticUsesH265OverWiFi
                ? "Uses H.265 over Wi-Fi when your phone and Mac both support it, and H.264 otherwise."
                : "Uses H.264, which works with every phone."
        case .h264:
            return "Works with every phone."
        case .h265:
            if isMirroring, let session = mirrorSession, session.hasPicture, session.videoSelection.codec == .h264 {
                return "This phone couldn't use H.265, so it's using H.264."
            }
            return "Can look sharper at the same bitrate. Switches to H.264 if your phone can't use it."
        }
    }
}
