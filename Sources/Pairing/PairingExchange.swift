import Foundation
import CryptoKit
import SRP
import Shared

// The SRP-6a pairing exchange, P1–P8 (docs/PAIRING.md, "Pairing"), as two socket-free state machines.
// PairingHost and PairingClient drive them over a MsgConn; the selftest also drives them directly.
//
// Details the protocol summary doesn't pin down:
// - `K` is the RFC 2945 session key H(S) = SHA-512 of the padded SRP premaster secret (64 bytes), the same value
//   swift-srp hashes into M1 and M2.
// - thN is SHA-256 over the concatenated pairSetup payloads P1..PN (the JSON bytes after the type byte, exactly as
//   sent and received).
// - A box is ChaCha20-Poly1305 ciphertext ‖ tag under Kenc, without the nonce (the nonces are fixed per step):
//   P5 "rr1-PS-Msg05"/th4, P6 "rr1-PS-Msg06"/th5, P7 "rr1-PS-Msg07"/th6, P8 "rr1-PS-Msg08"/th7.

/// JSON on the wire; Data fields are base64.
struct PairSetupMsg: Codable {
    var step: Int
    var v: Int?
    var clientID: String?
    var hostID: String?
    var salt: Data?
    var B: Data?
    var A: Data?
    var M1: Data?
    var M2: Data?
    var box: Data?
    var error: String?

    init(step: Int, v: Int? = nil, clientID: String? = nil, hostID: String? = nil, salt: Data? = nil, B: Data? = nil,
         A: Data? = nil, M1: Data? = nil, M2: Data? = nil, box: Data? = nil, error: String? = nil) {
        self.step = step; self.v = v; self.clientID = clientID; self.hostID = hostID; self.salt = salt; self.B = B
        self.A = A; self.M1 = M1; self.M2 = M2; self.box = box; self.error = error
    }

    func encoded() -> Data { try! JSONEncoder().encode(self) }
    static func decode(_ d: Data) -> PairSetupMsg? { try? JSONDecoder().decode(PairSetupMsg.self, from: d) }
}

/// P5 (client) and P6 (host) box contents.
struct PairPeerInfo: Codable {
    var name: String
    var model: String
    var port: UInt16?
    var addresses: [PeerAddress]?
    /// Optional: a peer from before kinds leaves it out (its record then guesses from `model`).
    var kind: MacKind?
}

enum PairCrypto {
    static let version = 1
    static let srp = SRPConfiguration<SHA512>(.N3072)
    static let sizeN = 384

    static func username(client: String, host: String) -> String { "rremote-pair-v1|" + client + "|" + host }

    static func th(_ parts: [Data]) -> Data {
        var h = SHA256()
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    /// K = H(S), see the note at the top.
    static func sessionKey(_ S: SRPKey) -> SymmetricKey {
        SymmetricKey(data: Data(SHA512.hash(data: S.with(padding: sizeN).bytes)))
    }

    static func kenc(_ K: SymmetricKey, th4: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: K, salt: Data("rremote-pair-v1-enc".utf8), info: th4, outputByteCount: 32)
    }

    static func pairKey(_ K: SymmetricKey, th6: Data, client: String, host: String) -> SymmetricKey {
        var info = th6
        info.append(Data(client.utf8)); info.append(Data(host.utf8))
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: K, salt: Data("rremote-pair-v1-key".utf8), info: info, outputByteCount: 32)
    }

    /// A name or model from the peer, as stored and logged: control characters (newlines would forge log lines)
    /// dropped, trimmed, at most 64 characters; "Mac" if nothing is left.
    static func displayName(_ s: String) -> String {
        let kept = String(String.UnicodeScalarView(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        let t = String(kept.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        return t.isEmpty ? "Mac" : t
    }

    static func nonce(_ step: Int) -> ChaChaPoly.Nonce {
        try! ChaChaPoly.Nonce(data: Data(String(format: "rr1-PS-Msg%02d", step).utf8))
    }

    static func seal(_ plain: Data, key: SymmetricKey, step: Int, aad: Data) -> Data {
        let b = try! ChaChaPoly.seal(plain, using: key, nonce: nonce(step), authenticating: aad)
        return b.ciphertext + b.tag
    }

    static func open(_ box: Data?, key: SymmetricKey, step: Int, aad: Data) -> Data? {
        guard let box, box.count >= 16 else { return nil }
        let ct = box.prefix(box.count - 16), tag = box.suffix(16)
        guard let sb = try? ChaChaPoly.SealedBox(nonce: nonce(step), ciphertext: ct, tag: tag) else { return nil }
        return try? ChaChaPoly.open(sb, using: key, authenticating: aad)
    }
}

// MARK: - Host side

/// What the host does after a message.
enum HostPairStep {
    /// Send this pairSetup payload and wait for the next message.
    case reply(Data)
    /// P3 with a wrong M1: send this (P4 error) and close.
    case wrongCode(Data)
    /// P7 verified: store `record` and `key`, then send `reply` (P8) and close.
    case commit(record: PairRecord, key: SymmetricKey, reply: Data)
    /// Send this error reply (P2 version) and close; nothing else changes.
    case refuse(Data)
    /// Malformed or out of order: close without a reply.
    case fail(String)
}

final class HostPairExchange {
    enum State { case p1, p3, p5, p7, done }
    private(set) var state = State.p1
    let me: DeviceIdentity
    private let code: String
    let port: UInt16
    let addresses: [PeerAddress]
    private(set) var clientID = ""
    private(set) var clientName: String?
    private var transcript: [Data] = []
    private var salt: [UInt8] = []
    private var verifier: SRPKey?
    private var serverKeys: SRPKeyPair?
    private var K: SymmetricKey?
    private var kenc: SymmetricKey?
    private var clientInfo: PairPeerInfo?
    /// The pair record this host already has for a device ID, if any. A P1 from a paired device is refused
    /// ("alreadyPaired"): pairing never replaces an existing pair (its key and its "can control" switch).
    private let existing: (String) -> PairRecord?
    /// After a refusal for an existing pair: its record (for the host's log and UI).
    private(set) var refusedExisting: PairRecord?

    init(me: DeviceIdentity, code: String, port: UInt16, addresses: [PeerAddress],
         existing: @escaping (String) -> PairRecord? = { _ in nil }) {
        self.me = me; self.code = code; self.port = port; self.addresses = addresses; self.existing = existing
    }

    /// busy/notPairing/expired replies, which aren't part of a transcript.
    static func errorReply(step: Int, _ error: String) -> Data { PairSetupMsg(step: step, error: error).encoded() }

    func receive(_ payload: Data) -> HostPairStep {
        guard let m = PairSetupMsg.decode(payload) else { state = .done; return .fail("bad pairSetup JSON") }
        switch (state, m.step) {
        case (.p1, 1):
            guard m.v == PairCrypto.version else { state = .done; return .refuse(Self.errorReply(step: 2, "version")) }
            guard let cid = m.clientID, validPeerID(cid), cid != me.deviceID else { state = .done; return .fail("bad clientID") }
            clientID = cid
            if let old = existing(cid) {
                state = .done
                refusedExisting = old
                return .refuse(Self.errorReply(step: 2, "alreadyPaired"))
            }
            transcript.append(payload)
            let client = SRPClient(configuration: PairCrypto.srp)
            let sv = client.generateSaltAndVerifier(username: PairCrypto.username(client: cid, host: me.deviceID),
                                                    password: code, saltLength: 32)   // SecRandom-backed (swift-srp)
            salt = sv.salt
            let v = sv.verifier
            verifier = v
            let keys = SRPServer(configuration: PairCrypto.srp).generateKeys(verifier: v)
            serverKeys = keys
            let p2 = PairSetupMsg(step: 2, hostID: me.deviceID, salt: Data(salt), B: Data(keys.public.bytes)).encoded()
            transcript.append(p2)
            state = .p3
            return .reply(p2)

        case (.p3, 3):
            state = .done   // whatever happens, no second P3
            guard let a = m.A, a.count == PairCrypto.sizeN, let m1 = m.M1, m1.count == 64,
                  let keys = serverKeys, let v = verifier else { return .fail("bad P3") }
            transcript.append(payload)
            let server = SRPServer(configuration: PairCrypto.srp)
            let A = SRPKey([UInt8](a), padding: PairCrypto.sizeN)
            do {
                let S = try server.calculateSharedSecret(clientPublicKey: A, serverKeys: keys, verifier: v)
                let m2 = try server.verifyClientProof(proof: [UInt8](m1), username: PairCrypto.username(client: clientID, host: me.deviceID),
                                                      salt: salt, clientPublicKey: A, serverPublicKey: keys.public, sharedSecret: S)
                K = PairCrypto.sessionKey(S)
                let p4 = PairSetupMsg(step: 4, M2: Data(m2)).encoded()
                transcript.append(p4)
                kenc = PairCrypto.kenc(K!, th4: PairCrypto.th(transcript))
                state = .p5
                return .reply(p4)
            } catch SRPServerError.invalidClientProof {
                return .wrongCode(Self.errorReply(step: 4, "wrongCode"))
            } catch {
                return .fail("SRP: \(error)")
            }

        case (.p5, 5):
            state = .done
            guard let kenc, let plain = PairCrypto.open(m.box, key: kenc, step: 5, aad: PairCrypto.th(transcript)),
                  let info = try? JSONDecoder().decode(PairPeerInfo.self, from: plain) else { return .fail("bad P5 box") }
            transcript.append(payload)
            let clean = PairPeerInfo(name: PairCrypto.displayName(info.name), model: PairCrypto.displayName(info.model),
                                     kind: info.kind)
            clientInfo = clean
            clientName = clean.name
            let mine = PairPeerInfo(name: me.name, model: me.model, port: port, addresses: addresses, kind: me.kind)
            let box = PairCrypto.seal(try! JSONEncoder().encode(mine), key: kenc, step: 6, aad: PairCrypto.th(transcript))
            let p6 = PairSetupMsg(step: 6, box: box).encoded()
            transcript.append(p6)
            state = .p7
            return .reply(p6)

        case (.p7, 7):
            state = .done
            let th6 = PairCrypto.th(transcript)
            guard let kenc, let K, let info = clientInfo,
                  PairCrypto.open(m.box, key: kenc, step: 7, aad: th6) == Data("commit".utf8) else { return .fail("bad P7 box") }
            transcript.append(payload)
            let key = PairCrypto.pairKey(K, th6: th6, client: clientID, host: me.deviceID)
            let rec = PairRecord(peerDeviceID: clientID, peerName: info.name, peerModel: info.model, pairedAt: Date(),
                                 peerMayControlMe: true, peerAllowsMe: nil, addresses: [], peerKind: info.kind)
            let box = PairCrypto.seal(Data("ok".utf8), key: kenc, step: 8, aad: PairCrypto.th(transcript))
            return .commit(record: rec, key: key, reply: PairSetupMsg(step: 8, box: box).encoded())

        default:
            state = .done
            return .fail("unexpected step \(m.step)")
        }
    }
}

// MARK: - Client side

enum ClientPairStep {
    case send(Data)
    /// P8 verified: store `record` with `key`.
    case done(record: PairRecord, key: SymmetricKey)
}

final class ClientPairExchange {
    private enum State { case start, p2, p4, p6, p8, done }
    private var state = State.start
    let me: DeviceIdentity
    private let code: String
    private let dialed: PeerAddress?
    private var transcript: [Data] = []
    private var hostID = ""
    private var salt: [UInt8] = []
    private var keys: SRPKeyPair?
    private var S: SRPKey?
    private var m1: [UInt8] = []
    private var K: SymmetricKey?
    private var kenc: SymmetricKey?
    private var hostInfo: PairPeerInfo?
    /// This Mac's pair record for a device ID, if any. A host whose P2 claims a paired device ID is refused before
    /// P3 (`PairingError.alreadyPaired`, the code isn't used): pairing never replaces an existing pair.
    private let existing: (String) -> PairRecord?

    init(me: DeviceIdentity, code: String, dialed: PeerAddress?, existing: @escaping (String) -> PairRecord? = { _ in nil }) {
        self.me = me; self.code = code; self.dialed = dialed; self.existing = existing
    }

    func start() -> Data {
        let p1 = PairSetupMsg(step: 1, v: PairCrypto.version, clientID: me.deviceID).encoded()
        transcript.append(p1)
        state = .p2
        return p1
    }

    func receive(_ payload: Data) throws -> ClientPairStep {
        guard let m = PairSetupMsg.decode(payload) else { throw PairingError.protocolError("bad pairSetup JSON") }
        if let e = m.error {
            state = .done
            switch e {
            case "wrongCode": throw PairingError.wrongCode
            case "notPairing": throw PairingError.notPairing
            case "busy": throw PairingError.busy
            case "expired": throw PairingError.expired
            case "version": throw PairingError.version
            case "alreadyPaired": throw PairingError.peerHasPairing
            default: throw PairingError.protocolError("host error \(e)")
            }
        }
        switch (state, m.step) {
        case (.p2, 2):
            guard let h = m.hostID, validPeerID(h), h != me.deviceID, let s = m.salt, s.count == 32,
                  let b = m.B, b.count == PairCrypto.sizeN else { throw PairingError.protocolError("bad P2") }
            if let old = existing(h) { state = .done; throw PairingError.alreadyPaired(old.peerName) }
            transcript.append(payload)
            hostID = h; salt = [UInt8](s)
            let client = SRPClient(configuration: PairCrypto.srp)
            let keys = client.generateKeys()
            self.keys = keys
            let B = SRPKey([UInt8](b), padding: PairCrypto.sizeN)
            let user = PairCrypto.username(client: me.deviceID, host: h)
            do {
                let S = try client.calculateSharedSecret(username: user, password: code, salt: salt, clientKeys: keys, serverPublicKey: B)
                self.S = S
                m1 = client.calculateClientProof(username: user, salt: salt, clientPublicKey: keys.public, serverPublicKey: B, sharedSecret: S)
            } catch { throw PairingError.protocolError("SRP: \(error)") }
            let p3 = PairSetupMsg(step: 3, A: Data(keys.public.bytes), M1: Data(m1)).encoded()
            transcript.append(p3)
            state = .p4
            return .send(p3)

        case (.p4, 4):
            guard let m2 = m.M2, let keys, let S else { throw PairingError.protocolError("bad P4") }
            do {
                try SRPClient(configuration: PairCrypto.srp).verifyServerProof(serverProof: [UInt8](m2), clientProof: m1,
                                                                               clientPublicKey: keys.public, sharedSecret: S)
            } catch { throw PairingError.protocolError("the host's proof is wrong") }
            transcript.append(payload)
            K = PairCrypto.sessionKey(S)
            let kenc = PairCrypto.kenc(K!, th4: PairCrypto.th(transcript))
            self.kenc = kenc
            let mine = PairPeerInfo(name: me.name, model: me.model, kind: me.kind)
            let box = PairCrypto.seal(try! JSONEncoder().encode(mine), key: kenc, step: 5, aad: PairCrypto.th(transcript))
            let p5 = PairSetupMsg(step: 5, box: box).encoded()
            transcript.append(p5)
            state = .p6
            return .send(p5)

        case (.p6, 6):
            guard let kenc, let plain = PairCrypto.open(m.box, key: kenc, step: 6, aad: PairCrypto.th(transcript)),
                  let info = try? JSONDecoder().decode(PairPeerInfo.self, from: plain) else { throw PairingError.protocolError("bad P6 box") }
            transcript.append(payload)
            hostInfo = PairPeerInfo(name: PairCrypto.displayName(info.name), model: PairCrypto.displayName(info.model),
                                    port: info.port, addresses: info.addresses, kind: info.kind)
            let box = PairCrypto.seal(Data("commit".utf8), key: kenc, step: 7, aad: PairCrypto.th(transcript))
            let p7 = PairSetupMsg(step: 7, box: box).encoded()
            transcript.append(p7)
            state = .p8
            return .send(p7)

        case (.p8, 8):
            state = .done
            guard let kenc, let K, let info = hostInfo,
                  PairCrypto.open(m.box, key: kenc, step: 8, aad: PairCrypto.th(transcript)) == Data("ok".utf8)
            else { throw PairingError.protocolError("bad P8 box") }
            // pairKey binds th6 = P1..P6; the transcript now ends at P7.
            let th6 = PairCrypto.th(Array(transcript.prefix(6)))
            let key = PairCrypto.pairKey(K, th6: th6, client: me.deviceID, host: hostID)
            var addrs = info.addresses ?? []
            if let d = dialed, !addrs.contains(d) { addrs.append(d) }
            let rec = PairRecord(peerDeviceID: hostID, peerName: info.name, peerModel: info.model, pairedAt: Date(),
                                 peerMayControlMe: false, peerAllowsMe: nil, addresses: addrs,
                                 lastConnected: nil, lastAddress: dialed, peerKind: info.kind)
            return .done(record: rec, key: key)

        default:
            state = .done
            throw PairingError.protocolError("unexpected step \(m.step)")
        }
    }
}


// MARK: - In memory

/// Runs P1–P8 between the two state machines with no sockets and no stores: the transport-agnostic check used by
/// pairing-selftest. Same code paths as PairingHost and PairingClient, minus the window, TLS and storage.
/// `tamper(n, &payload)` may change message Pn on its way.
public enum PairingInMemory {
    public struct Outcome: Sendable {
        public let hostRecord: PairRecord, hostKey: SymmetricKey
        public let clientRecord: PairRecord, clientKey: SymmetricKey
    }
    public static func run(host: DeviceIdentity, client: DeviceIdentity, hostCode: String, clientCode: String,
                           tamper: ((Int, inout Data) -> Void)? = nil) -> Result<Outcome, PairingError> {
        let h = HostPairExchange(me: host, code: hostCode, port: defaultPort, addresses: [])
        let c = ClientPairExchange(me: client, code: clientCode, dialed: nil)
        var toHost = c.start()
        var step = 1
        do {
            while true {
                tamper?(step, &toHost); step += 1
                var toClient: Data
                var commit: (PairRecord, SymmetricKey)?
                switch h.receive(toHost) {
                case .reply(let d), .refuse(let d), .wrongCode(let d): toClient = d
                case .commit(let r, let k, let d): toClient = d; commit = (r, k)
                case .fail(let why): return .failure(.protocolError("host: " + why))
                }
                tamper?(step, &toClient); step += 1
                switch try c.receive(toClient) {
                case .send(let d): toHost = d
                case .done(let r, let k):
                    guard let (hr, hk) = commit else { return .failure(.protocolError("client done before the host")) }
                    return .success(Outcome(hostRecord: hr, hostKey: hk, clientRecord: r, clientKey: k))
                }
            }
        } catch let e as PairingError {
            return .failure(e)
        } catch {
            return .failure(.protocolError("\(error)"))
        }
    }
}
