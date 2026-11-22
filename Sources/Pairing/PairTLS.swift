import Foundation
import Network
import CryptoKit
import Security
import Shared

// TLS 1.2 PSK for pairing and paired sessions (docs/PAIRING.md, "Pairing" and "Sessions"). ConnectFailure lives in
// Sources/Shared/Connection.swift (next to CloseReason).

public enum PairTLS {
    /// TLS_PSK_WITH_AES_128_GCM_SHA256: not forward secret. Only with `forwardSecrecy` off.
    public static let suitePSK: UInt16 = 0x00A8
    /// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256: forward secret. Always used for pairing (the pairing PSK is
    /// public), and for sessions while `forwardSecrecy` is on (the default).
    public static let suiteECDHEPSK: UInt16 = 0xCCAC

    /// The steady-state forward-secrecy switch (docs/PAIRING.md). On by default since the Wired 500 bench
    /// (2026-11-22: about 8-10 % less throughput on full-screen noise, no change on desktop content or input latency).
    /// `REMOTE_TLS_FS=0` turns it off. While on, a client's session parameters offer [0xCCAC, 0xA8], and
    /// a host requires 0xCCAC on paired sessions. While off, a client offers [0xA8] and a host accepts either.
    /// Set it before building parameters.
    nonisolated(unsafe) public static var forwardSecrecy: Bool = forwardSecrecy(environment: ProcessInfo.processInfo.environment)

    /// `REMOTE_TLS_FS=0` is off; unset or any other value is on.
    public static func forwardSecrecy(environment env: [String: String]) -> Bool {
        env["REMOTE_TLS_FS"] != "0"
    }

    static let pairingIdentity = "rr1-pair"
    static let pairingPSK = Data(SHA256.hash(data: Data("rremote pairing transport v1".utf8)))
    static let exporterLabel = "EXPORTER-rremote-hello-v1"

    // MARK: Parameters

    /// Client, paired: identity "rr1:" + my device ID, the per-direction PSK, no hint and no selection block (a server
    /// hint with no client selection block fails the handshake, -9858).
    public static func sessionParameters(me: DeviceIdentity, host peerID: String, pairKey: SymmetricKey) -> NWParameters {
        sessionParameters(me: me, host: peerID, pairKey: pairKey, forwardSecret: forwardSecrecy)
    }

    /// As above, with the forward-secrecy choice explicit: `true` offers [0xCCAC, 0xA8], `false` offers [0xA8].
    public static func sessionParameters(me: DeviceIdentity, host peerID: String, pairKey: SymmetricKey,
                                         forwardSecret: Bool) -> NWParameters {
        let psk = tlsPSK(pairKey: pairKey, client: me.deviceID, host: peerID)
        return params(psks: [("rr1:" + me.deviceID, psk)], suites: forwardSecret ? [suiteECDHEPSK, suitePSK] : [suitePSK])
    }

    /// Client, pairing: the public pairing PSK, 0xCCAC only.
    public static func pairingParameters() -> NWParameters {
        params(psks: [(pairingIdentity, pairingPSK)], suites: [suiteECDHEPSK])
    }

    /// Host, the inner listener: one PSK per pair record (whatever its permission, so a peer that may not control
    /// this Mac still reaches notAllowed and unpair), and `rr1-pair` while a window is open.
    /// Both suites are configured; the host checks the negotiated one per connection (the server's suite list
    /// alone doesn't restrict what a client negotiates).
    public static func listenerParameters(me: DeviceIdentity, pairs: [(PairRecord, SymmetricKey)],
                                          pairingOpen: Bool) -> NWParameters {
        var psks: [(String, Data)] = []
        for (rec, key) in pairs {
            psks.append(("rr1:" + rec.peerDeviceID, tlsPSK(pairKey: key, client: rec.peerDeviceID, host: me.deviceID)))
        }
        if pairingOpen { psks.append((pairingIdentity, pairingPSK)) }
        if psks.isEmpty {
            // A TLS-PSK server needs at least one key. A random one nobody knows: every identity gets -9864.
            psks.append(("rr1-none", Data(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })))
        }
        let p = params(psks: psks, suites: [suiteECDHEPSK, suitePSK])
        p.allowLocalEndpointReuse = true
        return p
    }

    // MARK: Hello proof

    /// Client: base64 HMAC-SHA256(tlsPSK, "rremote-hello-v1" ‖ my ID ‖ host ID ‖ exporter). nil before the
    /// connection is ready.
    public static func helloProof(_ conn: NWConnection, me: DeviceIdentity, host peerID: String, pairKey: SymmetricKey) -> String? {
        proof(conn, client: me.deviceID, host: peerID, pairKey: pairKey).map { $0.base64EncodedString() }
    }

    /// Host: does `proof` (from hello or unpair) come from the holder of `pairKey` on this very TLS session?
    /// Compared in constant time.
    public static func verifyHelloProof(_ proof: String, conn: NWConnection, me: DeviceIdentity, client peerID: String,
                                        pairKey: SymmetricKey) -> Bool {
        guard let got = Data(base64Encoded: proof), got.count == 32,
              let want = self.proof(conn, client: peerID, host: me.deviceID, pairKey: pairKey) else { return false }
        return constantTimeEqual(got, want)
    }

    static func proof(_ conn: NWConnection, client: String, host: String, pairKey: SymmetricKey) -> Data? {
        guard let md = metadata(conn), let exporter = exporter(md) else { return nil }
        let k = SymmetricKey(data: tlsPSK(pairKey: pairKey, client: client, host: host))
        var msg = Data("rremote-hello-v1".utf8)
        msg.append(Data(client.utf8)); msg.append(Data(host.utf8)); msg.append(exporter)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: k))
    }

    // MARK: Suites and failures

    /// The suite this connection negotiated (nil before it is ready).
    public static func negotiatedSuite(_ conn: NWConnection) -> UInt16? {
        guard let md = metadata(conn) else { return nil }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(md).rawValue
    }

    /// Pairing: only 0xCCAC. Paired session: 0xCCAC, or also 0xA8 while `forwardSecrecy` is off.
    public static func negotiatedSuiteAllowed(_ conn: NWConnection, pairing: Bool) -> Bool {
        negotiatedSuiteAllowed(conn, pairing: pairing, requireForwardSecret: forwardSecrecy)
    }

    public static func negotiatedSuiteAllowed(_ conn: NWConnection, pairing: Bool, requireForwardSecret: Bool) -> Bool {
        guard let s = negotiatedSuite(conn) else { return false }
        if s == suiteECDHEPSK { return true }
        return s == suitePSK && !pairing && !requireForwardSecret
    }

    /// -9864 → .unpaired, -9820 → .badKey
    public static func classify(_ error: NWError) -> ConnectFailure? {
        guard case .tls(let st) = error else { return nil }
        switch st {
        case -9864: return .unpaired    // errSSLUnknownPSKIdentity: the host has no key for us
        case -9820, -9846: return .badKey   // bad record MAC (the alert, or the record itself): keys out of sync
        default: return nil
        }
    }

    /// A failure that a listener rebuild on the host causes for a few ms: the connection landed in the old
    /// listener's backlog (-9816, closed without notification) or found the port between two listeners
    /// (ECONNREFUSED). Worth one or two quick redials before ready; never after.
    public static func isRebuildRace(_ r: CloseReason) -> Bool {
        switch r {
        case .tls(.tls(let st)): return st == -9816
        case .network(.posix(let c)): return c == .ECONNREFUSED || c == .ECONNRESET
        default: return false
        }
    }

    // MARK: Internals

    /// The per-direction TLS PSK: HKDF-SHA256(pairKey, salt "rremote-tls-psk-v1", info "C>H" ‖ C ‖ H, 32).
    static func tlsPSK(pairKey: SymmetricKey, client: String, host: String) -> Data {
        let info = Data(("C>H" + client + host).utf8)
        let k = HKDF<SHA256>.deriveKey(inputKeyMaterial: pairKey, salt: Data("rremote-tls-psk-v1".utf8), info: info,
                                       outputByteCount: 32)
        return k.withUnsafeBytes { Data($0) }
    }

    static func params(psks: [(String, Data)], suites: [UInt16]) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        for (id, key) in psks {
            let k = key.withUnsafeBytes { DispatchData(bytes: $0) }
            let i = Data(id.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(sec, k as __DispatchData, i as __DispatchData)
        }
        for s in suites { sec_protocol_options_append_tls_ciphersuite(sec, tls_ciphersuite_t(rawValue: s)!) }
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        // Every session does a full PSK handshake. With resumption on, macOS 15 lets a client resume an earlier
        // session to the same address under another identity, which skips the host's PSK lookup (the hello proof
        // still refuses it). A resumed session would also reuse old key material and lose forward secrecy.
        sec_protocol_options_set_tls_resumption_enabled(sec, false)
        sec_protocol_options_set_tls_tickets_enabled(sec, false)
        let p = NWParameters(tls: tls, tcp: tcp)
        p.serviceClass = .interactiveVideo
        return p
    }

    static func metadata(_ conn: NWConnection) -> sec_protocol_metadata_t? {
        (conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)?.securityProtocolMetadata
    }

    static func exporter(_ md: sec_protocol_metadata_t) -> Data? {
        let label = exporterLabel
        let d: DispatchData? = label.withCString { p in
            sec_protocol_metadata_create_secret(md, label.utf8.count, p, 32) as DispatchData?
        }
        guard let d, d.count == 32 else { return nil }
        return Data(d)
    }
}

func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var r: UInt8 = 0
    for (x, y) in zip(a, b) { r |= x ^ y }
    return r == 0
}
