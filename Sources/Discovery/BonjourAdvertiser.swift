import Foundation
import dnssd
import Shared

/// Bonjour service type of a Remote host.
public let bonjourServiceType = "_rremote._tcp"

/// The TXT record a hosting Mac advertises (txtvers 1).
///
/// | key | value |
/// |-----|-------|
/// | v   | 1 (TXT version) |
/// | pv  | protocol version |
/// | id  | device ID |
/// | nm  | computer name |
/// | hn  | LocalHostName (connect to `hn.local`) |
/// | md  | hw.model |
/// | h   | 1 = accepting sessions, 0 = running but can't serve |
/// | pr  | 1 while a pairing window is open |
/// | k   | MacKind raw value (laptop, mini, studio, imac, pro, unknown); missing or unrecognised = unknown |
public struct DiscoveryTXT: Equatable, Sendable {
    public var deviceID: String; public var name: String; public var localHostName: String; public var model: String
    public var accepting: Bool; public var pairing: Bool; public var protocolVersion: Int
    public var kind: MacKind
    /// Public memberwise init so the helper and tests can build one.
    public init(deviceID: String, name: String, localHostName: String, model: String, accepting: Bool, pairing: Bool,
                protocolVersion: Int, kind: MacKind = .unknown) {
        self.deviceID = deviceID; self.name = name; self.localHostName = localHostName; self.model = model
        self.accepting = accepting; self.pairing = pairing; self.protocolVersion = protocolVersion; self.kind = kind
    }

    public static let txtVersion = "1"

    /// Key/value pairs in a stable order.
    public var pairs: [(String, String)] {
        [("v", Self.txtVersion), ("pv", "\(protocolVersion)"), ("id", deviceID), ("nm", name), ("hn", localHostName),
         ("md", model), ("h", accepting ? "1" : "0"), ("pr", pairing ? "1" : "0"), ("k", kind.rawValue)]
    }

    /// The wire form: length-prefixed "key=value" strings (RFC 6763 §6). Values longer than 255 bytes are cut.
    public var recordData: Data {
        var d = Data()
        for (k, v) in pairs {
            var item = Array("\(k)=".utf8) + Array(v.utf8)
            if item.count > 255 { item = Array(item.prefix(255)) }
            d.append(UInt8(item.count))
            d.append(contentsOf: item)
        }
        return d
    }

    /// Parses a TXT dictionary as NWBrowser delivers it. Nil without an `id`, or with a TXT version other than 1.
    public init?(dictionary t: [String: String]) {
        guard let id = t["id"], !id.isEmpty, (t["v"] ?? Self.txtVersion) == Self.txtVersion else { return nil }
        deviceID = id
        name = t["nm"] ?? ""
        localHostName = t["hn"] ?? ""
        model = t["md"] ?? ""
        accepting = t["h"] == "1"
        pairing = t["pr"] == "1"
        protocolVersion = Int(t["pv"] ?? "") ?? 0
        kind = MacKind(rawValue: t["k"] ?? "") ?? .unknown
    }

    /// Parses the wire form (see `recordData`).
    public init?(recordData d: Data) {
        var t: [String: String] = [:]
        var i = d.startIndex
        while i < d.endIndex {
            let n = Int(d[i]); i = d.index(after: i)
            guard n > 0, d.distance(from: i, to: d.endIndex) >= n else { break }
            let item = d[i..<d.index(i, offsetBy: n)]
            i = d.index(i, offsetBy: n)
            guard let s = String(data: item, encoding: .utf8) else { continue }
            if let eq = s.firstIndex(of: "=") { t[String(s[..<eq])] = String(s[s.index(after: eq)...]) } else { t[s] = "" }
        }
        self.init(dictionary: t)
    }
}

/// Advertises `_rremote._tcp` on the host's public port with DNSServiceRegister. The port belongs to the relay's BSD
/// socket, not to an NWListener, so NWListener's own advertising can't be used. Runs on a private dispatch queue, so it
/// needs no run loop. The service name is the computer name (Bonjour renames it on a collision; browsers match on the
/// TXT `id`, never on the name). Thread-safe: every method hops to the queue.
public final class BonjourAdvertiser {
    private let queue = DispatchQueue(label: "remote.bonjour.advertise")
    private let port: UInt16
    private var txt: DiscoveryTXT
    private var ref: DNSServiceRef?
    /// stop() was called: no re-registration after an error.
    private var stopped = false
    /// The wait before registering again after an error (mDNSResponder restarted, …): 2 s, doubling to 60 s.
    private var retryDelay: TimeInterval = 2
    /// Called on the advertiser's queue with the registered service name, or with the error code (for logs).
    public var onEvent: ((String) -> Void)?

    public init(port: UInt16, txt: DiscoveryTXT) {
        self.port = port; self.txt = txt
    }

    deinit {
        if let r = ref { DNSServiceRefDeallocate(r) }
    }

    public func start() {
        queue.async { [self] in
            stopped = false
            register()
        }
    }

    /// On queue. Drops a failed registration and registers again after `retryDelay`.
    private func registrationFailed(_ why: String) {
        onEvent?(why + "; registering again in \(Int(retryDelay)) s")
        if let r = ref { DNSServiceRefDeallocate(r); ref = nil }
        let d = retryDelay
        retryDelay = min(60, retryDelay * 2)
        queue.asyncAfter(deadline: .now() + d) { [weak self] in
            guard let self, !self.stopped, self.ref == nil else { return }
            self.register()
        }
    }

    /// On queue.
    private func register() {
        do {
            guard ref == nil else { return }
            let data = txt.recordData
            var r: DNSServiceRef?
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            let err = data.withUnsafeBytes { raw -> DNSServiceErrorType in
                DNSServiceRegister(&r, 0, 0, txt.name.isEmpty ? nil : txt.name, bonjourServiceType, nil, nil,
                                   port.bigEndian, UInt16(raw.count), raw.baseAddress, { _, _, err, name, _, _, ctx in
                    guard let ctx else { return }
                    let me = Unmanaged<BonjourAdvertiser>.fromOpaque(ctx).takeUnretainedValue()
                    if err == kDNSServiceErr_NoError {
                        me.retryDelay = 2
                        me.onEvent?("registered \(name.map { String(cString: $0) } ?? "?")")
                    } else {
                        me.registrationFailed("register error \(err)")   // on queue (DNSServiceSetDispatchQueue)
                    }
                }, ctx)
            }
            guard err == kDNSServiceErr_NoError, let r else { registrationFailed("DNSServiceRegister failed: \(err)"); return }
            DNSServiceSetDispatchQueue(r, queue)
            ref = r
        }
    }

    /// Replaces the TXT record (for example `pr` when a pairing window opens, or `h` when permissions change).
    public func update(_ txt: DiscoveryTXT) {
        queue.async { [self] in
            let nameChanged = txt.name != self.txt.name
            self.txt = txt
            guard let r = ref else { return }
            if nameChanged {   // the name is part of the registration: register again
                DNSServiceRefDeallocate(r); ref = nil
                register()
                return
            }
            let data = txt.recordData
            let err = data.withUnsafeBytes { raw in
                DNSServiceUpdateRecord(r, nil, 0, UInt16(raw.count), raw.baseAddress, 0)
            }
            if err != kDNSServiceErr_NoError { onEvent?("DNSServiceUpdateRecord failed: \(err)") }
        }
    }

    public func stop() {
        queue.sync {
            stopped = true
            if let r = ref { DNSServiceRefDeallocate(r); ref = nil }
        }
    }
}
