import Foundation
import Network
import CryptoKit
import Shared

/// What to do with a connection, from its first message.
public enum AuthDecision: Sendable {
    case session(PairRecord)
    case pairing                         // hand the connection to PairingHost
    case unpair(peerID: String)          // the helper replies unpairAck, removes the record, rebuilds the listener
    case reject(HelloRejectReason)
}

/// The host's gate (docs/PAIRING.md, "Sessions"). Called by the helper on the first message of
/// every connection, with the MsgConn still at the pre-auth frame limit. Completing TLS proves nothing by itself
/// (the pairing PSK is public while a window is open); only a valid proof or pairSetup gets through.
public final class HostAuthenticator: @unchecked Sendable {
    private let store: PairStore
    private let me: DeviceIdentity

    public init(store: PairStore, me: DeviceIdentity) {
        self.store = store; self.me = me
    }

    /// - pairSetup: `.pairing` whenever the connection negotiated 0xCCAC, even if `pairingOpen` is false, so that
    ///   PairingHost can answer notPairing/busy on the wire (a P1 that raced the listener rebuild); else
    ///   `.reject(.version)`.
    /// - hello: the proof under that peer's key on this TLS session, then the permission, then the
    ///   suite (0xA8 is refused while PairTLS.forwardSecrecy is on: `.reject(.forwardSecrecy)`).
    /// - hello without deviceID: `.reject(.badProof)`.
    /// - unpair: the proof as for hello; any permission.
    /// - anything else: `.reject(.badProof)`.
    public func decide(type: MsgType, payload: Data, conn: NWConnection, pairingOpen: Bool) -> AuthDecision {
        switch type {
        case .pairSetup:
            return PairTLS.negotiatedSuiteAllowed(conn, pairing: true) ? .pairing : .reject(.version)

        case .hello:
            guard let h = try? JSONDecoder().decode(Hello.self, from: payload) else { return .reject(.version) }
            guard let id = h.deviceID, let proof = h.proof,
                  let rec = verify(id: id, proof: proof, conn: conn) else { return .reject(.badProof) }
            guard h.version >= 4 else { return .reject(.version) }
            guard rec.peerMayControlMe else { return .reject(.notAllowed) }
            guard PairTLS.negotiatedSuiteAllowed(conn, pairing: false) else {
                return PairTLS.negotiatedSuite(conn) == PairTLS.suitePSK ? .reject(.forwardSecrecy) : .reject(.version)
            }
            return .session(rec)

        case .unpair:
            guard let m = try? JSONDecoder().decode(UnpairMsg.self, from: payload),
                  verify(id: m.deviceID, proof: m.proof, conn: conn) != nil else { return .reject(.badProof) }
            return .unpair(peerID: m.deviceID)

        default:
            return .reject(.badProof)
        }
    }

    /// The record for `id` if `proof` was made with its pair key on this connection. Unknown IDs and missing keys
    /// cost the same HMAC as a wrong proof, so they can't be told apart by timing.
    private func verify(id: String, proof: String, conn: NWConnection) -> PairRecord? {
        let rec = validPeerID(id) ? store.record(id) : nil
        let key = rec.flatMap { try? store.key($0.peerDeviceID) } ?? SymmetricKey(size: .bits256)
        let ok = PairTLS.verifyHelloProof(proof, conn: conn, me: me, client: id, pairKey: key)
        return ok ? rec : nil
    }
}
