import Foundation
import IOKit.ps

/// What sort of Mac a peer is, for its icon. Sent in the Bonjour TXT (`k`), the pairing boxes (P5/P6), the hello and
/// the hello ack, and stored in the pair record (`peerKind`). Decoding is lenient: a value this build doesn't know
/// (a newer Mac type) becomes `.unknown`, so it never fails a hello, a pairing box or pairs.json.
public enum MacKind: String, Codable, CaseIterable, Sendable {
    case laptop, mini, studio, imac, pro, unknown

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        self = MacKind(rawValue: s) ?? .unknown
    }

    /// SF Symbol (all present on macOS 26).
    public var symbol: String {
        switch self {
        case .laptop: return "laptopcomputer"
        case .mini: return "macmini"
        case .studio: return "macstudio"
        case .imac: return "desktopcomputer"
        case .pro: return "macpro.gen3"
        case .unknown: return "display"
        }
    }

    public var displayName: String {
        switch self {
        case .laptop: return "MacBook"
        case .mini: return "Mac mini"
        case .studio: return "Mac Studio"
        case .imac: return "iMac"
        case .pro: return "Mac Pro"
        case .unknown: return "Mac"
        }
    }

    /// Model IDs that don't name their family (Apple's "Identify your Mac" pages). MacBooks aren't listed: a built-in
    /// battery finds them, whatever their model ID.
    static let models: [String: MacKind] = {
        var m: [String: MacKind] = [:]
        for id in ["Macmini9,1", "Mac14,3", "Mac14,12", "Mac16,10", "Mac16,11", "Mac17,16", "Mac18,5"] { m[id] = .mini }
        for id in ["Mac13,1", "Mac13,2", "Mac14,13", "Mac14,14", "Mac15,14", "Mac16,9", "Mac17,14", "Mac17,15"] { m[id] = .studio }
        for id in ["iMac21,1", "iMac21,2", "Mac15,4", "Mac15,5", "Mac16,2", "Mac16,3", "Mac18,2"] { m[id] = .imac }
        m["Mac14,8"] = .pro
        return m
    }()

    /// A built-in battery means a laptop; else the model table; else the older family prefixes; else unknown.
    public static func detect(model: String?, hasInternalBattery: Bool) -> MacKind {
        if hasInternalBattery { return .laptop }
        let id = (model ?? "").trimmingCharacters(in: .whitespaces)
        if let k = models[id] { return k }
        let l = id.lowercased()
        if l.hasPrefix("macbook") { return .laptop }
        if l.hasPrefix("macmini") { return .mini }
        if l.hasPrefix("imac") { return .imac }
        if l.hasPrefix("macpro") { return .pro }
        return .unknown
    }

    /// This Mac. Read once per process.
    public static let current: MacKind = detect(model: hwModel(), hasInternalBattery: hasInternalBattery())

    /// sysctl hw.model ("Mac14,13"), nil if it can't be read.
    public static func hwModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    /// An IOKit power source of type InternalBattery.
    public static func hasInternalBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        return list.contains { ps in
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else { return false }
            return d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }
}
