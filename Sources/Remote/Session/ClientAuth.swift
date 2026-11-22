import Foundation
import Network
import CryptoKit
import Shared
import Pairing
import Discovery
import HostServiceAPI

// How a session authenticates (docs/PAIRING.md, "Sessions", client side): `--pair <peerDeviceID>` names the pair; the
// pair key comes from the store, with a TLS PSK per pair and the hello proof. There is no other way in.

struct ClientAuth {
    let me: DeviceIdentity
    let hostID: String
    let key: SymmetricKey
    func parameters() -> NWParameters { PairTLS.sessionParameters(me: me, host: hostID, pairKey: key) }
    /// The hello's auth fields, once TLS is up (the proof covers the TLS exporter).
    func fill(_ h: inout Hello, conn: NWConnection) -> Bool {
        guard let proof = PairTLS.helloProof(conn, me: me, host: hostID, pairKey: key) else { return false }
        h.deviceID = me.deviceID; h.proof = proof; h.clientKind = me.kind
        return true
    }
}

/// The session's auth, or the exit to take (no such pair).
func makeClientAuth(pair: String) -> Result<ClientAuth, SessionExitError> {
    let store = PairStores.shared()
    guard store.record(pair) != nil, let key = try? store.key(pair) else {
        log("no pair record or key for \(pair)")
        return .failure(SessionExitError(code: .unpaired))
    }
    return .success(ClientAuth(me: DeviceIdentity.local(), hostID: pair, key: key))
}

// MARK: - Path

enum PathClass {
    /// Tailscale's CGNAT range 100.64/10, its ULA fd7a:115c:a1e0::/48, or a MagicDNS name.
    static func isTailnet(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if h.hasSuffix(".ts.net") { return true }
        if let v4 = IPv4Address(h) {
            let b = [UInt8](v4.rawValue)
            return b[0] == 100 && (b[1] & 0xC0) == 64
        }
        if let v6 = IPv6Address(stripZone(h)) {
            let b = [UInt8](v6.rawValue)
            return b[0] == 0xfd && b[1] == 0x7a && b[2] == 0x11 && b[3] == 0x5c && b[4] == 0xa1 && b[5] == 0xe0
        }
        return false
    }

    /// Private, link-local or loopback addresses, and names that stay on the LAN (.local, single labels).
    static func isLocal(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if isTailnet(h) { return false }
        if let v4 = IPv4Address(h) {
            let b = [UInt8](v4.rawValue)
            return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (b[1] & 0xF0) == 16) || (b[0] == 192 && b[1] == 168)
                || (b[0] == 169 && b[1] == 254)
        }
        if let v6 = IPv6Address(stripZone(h)) {
            let b = [UInt8](v6.rawValue)
            return v6 == .loopback || (b[0] == 0xfe && (b[1] & 0xC0) == 0x80) || (b[0] & 0xFE) == 0xfc
        }
        return h.hasSuffix(".local") || !h.contains(".")
    }

    private static func stripZone(_ h: String) -> String { h.split(separator: "%").first.map(String.init) ?? h }

    /// wan for pathInfo and unackedLimit: a tailnet or non-private address.
    static func isWAN(_ host: String) -> Bool { !isLocal(host) }

    /// The session's default bitrate (Mbps) and frame-rate cap when the user set none: LAN 60; tailnet direct 30;
    /// relayed or unknown non-LAN 10 Mbps at 60 Hz.
    static func defaults(path: PathKind?, host: String) -> (mbps: Int, hzCap: Int?) {
        switch path {
        case .lan?: return (60, nil)
        case .tailnetDirect?: return (30, nil)
        case .tailnetRelayed?, .tailnetUnknown?: return (10, 60)
        case .manual?, nil: return isLocal(host) ? (60, nil) : (10, 60)
        }
    }
}

/// The client's RTT samples (ping/pong), for pathInfo: rttMs is the minimum over the last 10 s.
final class RttWindow {
    private var samples: [(t: UInt64, rtt: Double)] = []
    /// netQueue.
    func add(_ rttNs: UInt64, at t: UInt64 = nowNs()) {
        samples.append((t, Double(rttNs) / 1e6))
        let cutoff = t &- 10_000_000_000
        if let i = samples.firstIndex(where: { $0.t >= cutoff }), i > 0 { samples.removeFirst(i) }
    }
    var minMs: Double? { samples.map(\.rtt).min() }
}

/// makeClientAuth's failure: the exit to take.
struct SessionExitError: Error { let code: SessionExit }
