import Foundation
import Network
import CryptoKit
import Shared
import Pairing

// `swift run pairing-selftest`: the one-Mac tests for the pairing layer (docs/PAIRING.md, "What is and isn't tested"),
// in-process over real loopback TLS on ephemeral ports. A small host harness here plays the helper: it accepts on a
// PairListener, calls HostAuthenticator.decide on the first message, hands pairing to PairingHost, rebuilds the
// listener on store and window changes, and drops sessions whose peer lost its permission.
// Prints PASS/FAIL per case and exits non-zero on any failure. Never prints codes, keys or proofs.

// MARK: - Scratch state (never the real state dir)

let root = FileManager.default.temporaryDirectory.appendingPathComponent("pairing-selftest-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
setenv("REMOTE_STATE_DIR", root.appendingPathComponent("default").path, 1)
unsetenv("REMOTE_TLS_FS")
PairTLS.forwardSecrecy = false   // the off path; the default (on) runs in the FS tests below and in e2e-pairing.sh
let verbose = ProcessInfo.processInfo.environment["SELFTEST_VERBOSE"] == "1"
setvbuf(stdout, nil, _IOLBF, 0)

struct Failure: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }
func expect(_ ok: Bool, _ what: @autoclosure () -> String) throws { if !ok { throw Failure(what()) } }

func identity(_ name: String) -> DeviceIdentity {
    DeviceIdentity(deviceID: UUID().uuidString, name: name, model: "Mac14,9", localHostName: name.replacingOccurrences(of: " ", with: "-"))
}

func hex(_ s: UInt16?) -> String { s.map { String(format: "0x%04X", $0) } ?? "none" }

// MARK: - Mailbox: callback events to async/await, with timeouts

final class Mailbox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    private var waiter: (Int, CheckedContinuation<T?, Never>)?
    private var gen = 0

    /// Puts `x` back at the front (an event peeked at and not consumed).
    func unshift(_ x: T) { lock.lock(); items.insert(x, at: 0); lock.unlock() }

    func put(_ x: T) {
        lock.lock()
        if let (_, w) = waiter { waiter = nil; lock.unlock(); w.resume(returning: x); return }
        items.append(x)
        lock.unlock()
    }

    func take(_ timeout: TimeInterval) async -> T? {
        await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
            lock.lock()
            if !items.isEmpty { let x = items.removeFirst(); lock.unlock(); c.resume(returning: x); return }
            gen += 1
            let g = gen
            waiter = (g, c)
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
                lock.lock()
                if let (wg, w) = waiter, wg == g { waiter = nil; lock.unlock(); w.resume(returning: nil); return }
                lock.unlock()
            }
        }
    }
}

/// Polls `cond` (on the calling task) until true or `timeout`.
func until(_ timeout: TimeInterval, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return cond()
}

// MARK: - Host harness (plays the helper)

final class TestHost: @unchecked Sendable {
    let q = DispatchQueue(label: "selftest-host")
    let me: DeviceIdentity
    let dir: URL
    let store: FilePairStore
    let pairing: PairingHost
    let listener: PairListener
    var port: UInt16 = 0
    private var observer: AnyObject?
    private let lock = NSLock()
    private var _sessions: [(MsgConn, String)] = []
    /// Every open connection, held until it closes (MsgConn callbacks hold it weakly).
    private var _open: [ObjectIdentifier: MsgConn] = [:]
    private var _suites: [UInt16] = []
    private var _rebuilds = 0, _inFlight = 0
    var rebuilds: Int { lock.lock(); defer { lock.unlock() }; return _rebuilds }
    var inFlight: Int { lock.lock(); defer { lock.unlock() }; return _inFlight }

    /// Waits until no rebuild has been in flight for 100 ms. A connection that lands in the old listener's backlog
    /// during a rebuild is dropped (-9816 or ECONNREFUSED, a few ms); the cases test logic, not that race.
    func settle() async {
        var quiet = 0
        for _ in 0..<150 {
            quiet = inFlight == 0 ? quiet + 1 : 0
            if quiet >= 5 { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    /// Negotiated suites of the connections that got a session, host side, in order.
    var sessionSuites: [UInt16] { lock.lock(); defer { lock.unlock() }; return _suites }
    var liveSessions: Int { lock.lock(); defer { lock.unlock() }; return _sessions.count }

    /// Seconds to hold a pairing connection before PairingHost gets it (a stalled host, for the cancel case).
    var pairingDelay: TimeInterval = 0
    private var _pairingRequests = 0
    /// Pairing connections whose first message arrived.
    var pairingRequests: Int { lock.lock(); defer { lock.unlock() }; return _pairingRequests }

    init(name: String, lifetime: TimeInterval = 300, id: DeviceIdentity? = nil) {
        me = id ?? identity(name)
        dir = root.appendingPathComponent("host-\(name.replacingOccurrences(of: " ", with: "-"))-\(UUID().uuidString)")
        store = FilePairStore(directory: dir)
        pairing = PairingHost(store: store, me: me, lifetime: lifetime)
        listener = PairListener(queue: q)
        pairing.callbackQueue = q
        pairing.onChange = { [weak self] _ in self?.rebuild() }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
    }

    func start() async throws {
        observer = PairStores.observeChanges(queue: q) { [weak self] in self?.rebuild() }
        let ok = await withCheckedContinuation { c in q.async { self.rebuild { c.resume(returning: $0) } } }
        try expect(ok, "listener didn't start")
        port = listener.port!.rawValue
    }

    func stop() { q.sync { listener.cancel(); pairing.close(); _sessions.forEach { $0.0.close("stop") } }; observer = nil }

    /// Opens a window and waits for the listener rebuild that adds the pairing PSK (the host's UI shows the code to a
    /// human, so a real client never races it).
    func openWindow() async -> PairingWindowInfo {
        let n = rebuilds
        let w = pairing.open()
        _ = await until(2) { self.rebuilds > n }
        return w
    }

    /// Rebuilds the listener now and waits for it.
    func rebuildNow() async -> Bool {
        await withCheckedContinuation { c in q.async { self.rebuild { c.resume(returning: $0) } } }
    }

    /// On q. The PSK set from the store and the window; then drop sessions no longer allowed.
    func rebuild(_ done: ((Bool) -> Void)? = nil) {
        let pairs = store.records().compactMap { r in (try? store.key(r.peerDeviceID)).map { (r, $0) } }
        let p = PairTLS.listenerParameters(me: me, pairs: pairs, pairingOpen: pairing.isOpen)
        lock.lock(); _inFlight += 1; lock.unlock()
        listener.start(p) { [self] ok in
            lock.lock(); _rebuilds += 1; _inFlight -= 1
            let drop = _sessions.filter { store.record($0.1)?.peerMayControlMe != true }
            lock.unlock()
            drop.forEach { $0.0.close("peer no longer allowed") }
            done?(ok)
        }
    }

    private func accept(_ c: NWConnection) {
        let m = MsgConn(c, queue: q, maxPreAuthLength: MsgConn.preAuthLimit)
        if verbose { log("host: accepted \(c.endpoint)") }
        lock.lock(); _open[ObjectIdentifier(m)] = m; lock.unlock()
        var decided = false
        m.onMessage = { [weak self, weak m] t, d in
            guard let self, let m else { return }
            if decided {
                if t == .ping { var w = ByteWriter(); w.bytes(d); w.u64(nowNs()); m.send(.pong, w.data) }
                return
            }
            decided = true
            let auth = HostAuthenticator(store: self.store, me: self.me)
            switch auth.decide(type: t, payload: d, conn: c, pairingOpen: self.pairing.isOpen) {
            case .pairing:
                self.lock.lock(); self._pairingRequests += 1; self.lock.unlock()
                if self.pairingDelay > 0 {
                    self.q.asyncAfter(deadline: .now() + self.pairingDelay) {
                        self.pairing.handle(m, firstPayload: d, peerAddress: "\(c.endpoint)", queue: self.q)
                    }
                } else {
                    self.pairing.handle(m, firstPayload: d, peerAddress: "\(c.endpoint)", queue: self.q)
                }
            case .session(let rec):
                self.startSession(m, peer: rec.peerDeviceID)
            case .unpair(let id):
                try? self.store.remove(id)
                m.sendThenClose(.unpairAck, Data(), reason: .local("unpaired"), "unpaired")
            case .reject(let r):
                m.reject(r)
            }
        }
        m.onClose = { [weak self, weak m] why in
            guard let self, let m else { return }
            if verbose { log("host: connection closed: \(why)") }
            self.lock.lock(); self._sessions.removeAll { $0.0 === m }; self._open[ObjectIdentifier(m)] = nil; self.lock.unlock()
        }
        m.start()
    }

    private func startSession(_ m: MsgConn, peer: String) {
        m.authenticated = true
        lock.lock()
        _sessions.append((m, peer))
        _suites.append(PairTLS.negotiatedSuite(m.conn) ?? 0)
        lock.unlock()
        m.sendJSON(.helloAck, HelloAck(displays: [], codec: "hevc", source: "selftest"))
    }
}

// MARK: - Test client link

enum LinkEvent { case ready, msg(MsgType, Data), closed(CloseReason) }

final class Link: @unchecked Sendable {
    let q = DispatchQueue(label: "selftest-link")
    let m: MsgConn
    let box = Mailbox<LinkEvent>()
    init(port: UInt16, params: NWParameters) {
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: params)
        m = MsgConn(c, queue: q)
        m.retryWhileWaiting = false
        m.onMessage = { [box] t, d in box.put(.msg(t, d)) }
        m.onCloseReason = { [box] r in box.put(.closed(r)) }
        m.start { [box] in box.put(.ready) }
    }
    var conn: NWConnection { m.conn }
    func next(_ timeout: TimeInterval = 5) async -> LinkEvent? { await box.take(timeout) }
    func close() { q.async { self.m.close("test done") } }

    /// Waits for ready; throws with the close reason otherwise.
    func ready() async throws {
        switch await next() {
        case .ready: return
        case .closed(let r): throw Failure("not ready: \(r)")
        case .msg(let t, _): throw Failure("message \(t) before ready")
        case nil: throw Failure("not ready within 5 s")
        }
    }
}

/// Dials after every live host's listener has settled (see TestHost.settle).
/// Redials (up to 3 times) on the few-ms race a listener rebuild causes, as a real client should
/// (PairTLS.isRebuildRace). Other selftest processes can trigger rebuilds too: the change notification is global.
func dial(port: UInt16, params: NWParameters) async -> Link {
    var tries = 0
    while true {
        for h in liveHosts { await h.settle() }
        let l = Link(port: port, params: params)
        let ev = await l.next()
        if case .closed(let r) = ev, PairTLS.isRebuildRace(r), tries < 3 { tries += 1; continue }
        if let ev { l.box.unshift(ev) }
        return l
    }
}

enum Outcome: CustomStringConvertible {
    case ack, rejected(HelloRejectReason), tls(ConnectFailure?), closed(String), timeout
    var description: String {
        switch self {
        case .ack: return "helloAck"
        case .rejected(let r): return "helloReject(\(r.rawValue))"
        case .tls(let f): return "TLS failure (\(f.map { "\($0)" } ?? "unclassified"))"
        case .closed(let s): return "closed (\(s))"
        case .timeout: return "timeout"
        }
    }
}

func outcome(_ ev: LinkEvent?) -> Outcome {
    switch ev {
    case .msg(.helloAck, _): return .ack
    case .msg(let t, _): return .closed("unexpected \(t)")
    case .closed(.rejected(let r)): return .rejected(r)
    case .closed(.tls(let e)): return .tls(PairTLS.classify(e))
    case .closed(let r): return .closed("\(r)")
    case .ready: return .closed("ready twice")
    case nil: return .timeout
    }
}

func hello(deviceID: String? = nil, proof: String? = nil) -> Hello {
    Hello(version: protocolVersion, displays: [], codec: "hevc", bitrateMbps: 10, localCursor: false,
          deviceID: deviceID, proof: proof, clientKind: .studio)
}

/// A paired session attempt: TLS with the pair key, then a hello with the proof. Returns the outcome and the
/// still-open link on success.
func pairedHello(port: UInt16, me: DeviceIdentity, host: String, key: SymmetricKey, forwardSecret: Bool = false,
                 claim: DeviceIdentity? = nil, proof: String? = nil) async -> (Outcome, Link) {
    let l = await dial(port: port, params: PairTLS.sessionParameters(me: me, host: host, pairKey: key, forwardSecret: forwardSecret))
    switch await l.next() {
    case .ready: break
    case let ev: return (outcome(ev), l)
    }
    let who = claim ?? me
    let p = proof ?? PairTLS.helloProof(l.conn, me: who, host: host, pairKey: key)
    l.m.sendJSON(.hello, hello(deviceID: who.deviceID, proof: p))
    return (outcome(await l.next()), l)
}

/// The raw first step of pairing (P1), for busy and timeout cases.
func rawP1(port: UInt16, clientID: String = UUID().uuidString, params: NWParameters = PairTLS.pairingParameters()) async throws -> Link {
    let l = await dial(port: port, params: params)
    try await l.ready()
    l.m.send(.pairSetup, Data(#"{"step":1,"v":1,"clientID":"\#(clientID)"}"#.utf8))
    return l
}

func stepError(_ ev: LinkEvent?) -> String? {
    guard case .msg(.pairSetup, let d) = ev, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return o["error"] as? String ?? "step \(o["step"] ?? "?")"
}

func keyBytes(_ k: SymmetricKey) -> Data { k.withUnsafeBytes { Data($0) } }

func mode(_ url: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1 }

// MARK: - Cases

var results: [(String, String?)] = []

nonisolated(unsafe) var liveHosts: [TestHost] = []

@MainActor func run(_ name: String, timeout: TimeInterval = 40, _ body: @escaping @Sendable () async throws -> Void) async {
    for h in liveHosts { await h.settle() }
    let t0 = Date()
    let err: String? = await withTaskGroup(of: String?.self) { g in
        g.addTask { do { try await body(); return nil } catch { return "\(error)" } }
        g.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); return "timed out after \(Int(timeout)) s" }
        let r = await g.next()!
        g.cancelAll()
        return r
    }
    results.append((name, err))
    let ms = Int(Date().timeIntervalSince(t0) * 1000)
    print(err == nil ? "PASS  \(name)  (\(ms) ms)" : "FAIL  \(name): \(err!)")
}

let pc = PairingClient()

await run("code generation and normalization") {
    var firstDigits = Set<Character>()
    for _ in 0..<20_000 {
        let c = PairingCode.generate()
        try expect(PairingCode.normalize(c) == c, "a generated code doesn't normalize to itself")
        try expect(Set(c).count > 1 && !["123456", "654321", "012345"].contains(c), "a generated code is on the deny list")
        firstDigits.insert(c.first!)
    }
    try expect(firstDigits.count == 10, "first digits not spread over 0-9")
    try expect(PairingCode.normalize(" 482 913\n") == "482913", "spaces not stripped")
    for bad in ["48291", "4829134", "48a913", "482-913", "", "\u{0664}\u{0668}\u{0662}\u{0669}\u{0661}\u{0663}"] {
        try expect(PairingCode.normalize(bad) == nil, "normalize accepted a malformed code")
    }
    try expect(PairingCode.formatted("482913") == "482 913", "formatting")
}

await run("device identity and file pair store") {
    let dir = root.appendingPathComponent("store-\(UUID().uuidString)")
    let a = DeviceIdentity.local(stateDir: dir), b = DeviceIdentity.local(stateDir: dir)
    try expect(a.deviceID == b.deviceID && UUID(uuidString: a.deviceID) != nil, "device.json ID isn't stable")
    try expect(mode(dir.appendingPathComponent("device.json")) == 0o600, "device.json isn't 0600")
    try expect(mode(dir) == 0o700, "state dir isn't 0700")

    let s = FilePairStore(directory: dir)
    let fired = Mailbox<Bool>()
    let obs = PairStores.observeChanges(queue: DispatchQueue(label: "obs")) { fired.put(true) }
    let id = UUID().uuidString
    let key = SymmetricKey(size: .bits256)
    try s.save(PairRecord(peerDeviceID: id, peerName: "Peer", peerMayControlMe: false,
                          addresses: [PeerAddress(kind: .manual, host: "10.0.0.5")]), key: key)
    try expect(await fired.take(2) == true, "no change notification after save")
    try expect(keyBytes(try s.key(id)) == keyBytes(key), "key round trip")
    try expect(s.record(id)?.peerName == "Peer" && s.records().count == 1, "record round trip")
    try expect(mode(dir.appendingPathComponent("keys")) == 0o700, "keys/ isn't 0700")
    try expect(mode(dir.appendingPathComponent("keys/\(id)")) == 0o600, "key file isn't 0600")
    try expect(mode(dir.appendingPathComponent("pairs.json")) == 0o600, "pairs.json isn't 0600")
    // A second store on the same directory (the other process) sees it.
    try expect(FilePairStore(directory: dir).record(id) != nil, "a second store instance doesn't see the record")
    try s.update(id) { $0.peerMayControlMe = true; $0.peerAllowsMe = false }
    try expect(s.record(id)?.peerMayControlMe == true && s.record(id)?.peerAllowsMe == false, "update")
    do { try s.update(UUID().uuidString) { _ in }; throw Failure("update of a missing peer didn't throw") } catch PairStoreError.notFound {}
    do { try s.save(PairRecord(peerDeviceID: "../evil", peerName: "x", peerMayControlMe: true), key: key); throw Failure("a non-UUID peer ID was accepted") }
    catch PairStoreError.io {}
    do { _ = try s.key("../../etc/passwd"); throw Failure("a non-UUID key lookup didn't fail") } catch PairStoreError.notFound {}
    try s.remove(id)
    try expect(s.record(id) == nil, "record not removed")
    do { _ = try s.key(id); throw Failure("key not removed") } catch PairStoreError.notFound {}
    try s.remove(id)   // idempotent
    _ = obs
    try expect(PairStores.backend == .file, "an ad-hoc build should pick the file backend, got \(PairStores.backend)")
}

await run("in-memory SRP exchange (no sockets)") {
    let h = identity("Host"), c = identity("Client")
    switch PairingInMemory.run(host: h, client: c, hostCode: "482913", clientCode: "482913") {
    case .success(let o):
        try expect(keyBytes(o.hostKey) == keyBytes(o.clientKey), "the two sides derived different pair keys")
        try expect(o.hostRecord.peerDeviceID == c.deviceID && o.clientRecord.peerDeviceID == h.deviceID, "record peer IDs")
        try expect(o.hostRecord.peerMayControlMe && !o.clientRecord.peerMayControlMe, "default permissions")
        try expect(o.hostRecord.peerName == "Client" && o.clientRecord.peerName == "Host", "names from the boxes")
    case .failure(let e): throw Failure("right code failed: \(e)")
    }
    // Two runs with the same code give different keys (fresh SRP secrets and salt).
    if case .success(let a) = PairingInMemory.run(host: h, client: c, hostCode: "111222", clientCode: "111222"),
       case .success(let b) = PairingInMemory.run(host: h, client: c, hostCode: "111222", clientCode: "111222") {
        try expect(keyBytes(a.hostKey) != keyBytes(b.hostKey), "two pairings gave the same key")
    } else { throw Failure("repeat runs failed") }
    guard case .failure(.wrongCode) = PairingInMemory.run(host: h, client: c, hostCode: "482913", clientCode: "482914") else {
        throw Failure("a wrong code didn't give wrongCode")
    }
    // Tampering with any message P1..P7 breaks the exchange (transcript binding / AEAD / proofs). P8 is the last
    // message: only its box counts, and the AEAD covers that.
    for n in [1, 2, 3, 4, 5, 6, 7] {
        let r = PairingInMemory.run(host: h, client: c, hostCode: "482913", clientCode: "482913") { step, d in
            guard step == n, var o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            o["pad"] = "x"   // same fields, different bytes: only the transcript changes
            d = try! JSONSerialization.data(withJSONObject: o)
        }
        if case .success = r { throw Failure("tampering with P\(n) went unnoticed") }
    }
}

await run("Mac kinds: detection, pairing, old records, lenient decoding") {
    // MacKind.detect: a battery means a laptop, then the model table, then the family prefixes.
    let cases: [(String?, Bool, MacKind)] = [("Mac16,10", true, .laptop), ("Mac16,10", false, .mini), ("Mac14,13", false, .studio),
                                             ("Mac16,2", false, .imac), ("Mac14,8", false, .pro), ("Mac99,1", false, .unknown),
                                             ("MacBookPro18,3", false, .laptop), ("Macmini8,1", false, .mini),
                                             ("iMac20,1", false, .imac), ("MacPro7,1", false, .pro), (nil, false, .unknown)]
    for (m, b, want) in cases {
        let got = MacKind.detect(model: m, hasInternalBattery: b)
        try expect(got == want, "detect(\(m ?? "nil"), battery: \(b)) = \(got), want \(want)")
    }

    // A pairing stores each side's kind in the other's record.
    var h = identity("Host"), c = identity("Client")
    h.kind = .studio; c.kind = .laptop
    guard case .success(let o) = PairingInMemory.run(host: h, client: c, hostCode: "482913", clientCode: "482913") else {
        throw Failure("pairing failed")
    }
    try expect(o.hostRecord.peerKind == .laptop && o.clientRecord.peerKind == .studio,
               "kinds after pairing: host has \(String(describing: o.hostRecord.peerKind)), client has \(String(describing: o.clientRecord.peerKind))")
    try expect(o.hostRecord.iconOverride == nil && o.clientRecord.iconOverride == nil, "a new pair has no icon override")

    // An old record (no peerKind, no iconOverride) still decodes; its kind is guessed from its model. A kind this build
    // doesn't know decodes as unknown instead of failing pairs.json.
    let dir = root.appendingPathComponent("kinds-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let oldID = UUID().uuidString, newID = UUID().uuidString
    let json = """
    {"version": 1, "pairs": [
      {"peerDeviceID": "\(oldID)", "peerName": "Old Studio", "peerModel": "Mac14,13", "pairedAt": "2026-01-02T03:04:05Z",
       "peerMayControlMe": true, "addresses": []},
      {"peerDeviceID": "\(newID)", "peerName": "Future", "pairedAt": "2026-01-02T03:04:05Z", "peerMayControlMe": false,
       "addresses": [], "peerKind": "vision", "iconOverride": "mini"}]}
    """
    try Data(json.utf8).write(to: dir.appendingPathComponent("pairs.json"))
    let s = FilePairStore(directory: dir)
    guard let old = s.record(oldID), let fut = s.record(newID) else { throw Failure("records didn't decode: \(s.records().count)") }
    try expect(old.peerKind == nil && old.iconOverride == nil && old.kind == .studio && old.shownKind == .studio,
               "old record: peerKind \(String(describing: old.peerKind)), kind \(old.kind)")
    try expect(fut.peerKind == .unknown && fut.iconOverride == .mini && fut.shownKind == .mini, "unknown kind value")

    // Sessions refresh peerKind: only a known kind that differs is written.
    try expect(s.notePeerKind(oldID, .studio) && s.record(oldID)?.peerKind == .studio, "notePeerKind didn't store a new kind")
    try expect(!s.notePeerKind(oldID, .studio), "notePeerKind wrote an unchanged kind")
    try expect(!s.notePeerKind(oldID, nil) && !s.notePeerKind(oldID, .unknown) && s.record(oldID)?.peerKind == .studio,
               "a missing or unknown kind overwrote a known one")
    try s.update(oldID) { $0.iconOverride = .pro }
    try expect(FilePairStore(directory: dir).record(oldID)?.shownKind == .pro, "icon override round trip")

    // The wire: a hello or ack with a kind this build doesn't know still decodes.
    let hj = #"{"version":4,"displays":[],"codec":"hevc","bitrateMbps":10,"localCursor":false,"clientKind":"vision"}"#
    try expect((try? JSONDecoder().decode(Hello.self, from: Data(hj.utf8)))?.clientKind == .unknown, "hello with an unknown kind")
    let aj = #"{"displays":[],"codec":"hevc","source":"screen"}"#
    try expect((try? JSONDecoder().decode(HelloAck.self, from: Data(aj.utf8)))?.hostKind == nil, "ack without a kind")
}

// One host for most cases.
let H = TestHost(name: "Test Host")
try! await H.start()
liveHosts = [H]
let X = identity("Client X"), Y = identity("Client Y")
let xStore = FilePairStore(directory: root.appendingPathComponent("client-x"))
let yStore = FilePairStore(directory: root.appendingPathComponent("client-y"))
let hostAddr = { PeerAddress(kind: .manual, host: "127.0.0.1", port: H.port) }

await run("no window: pairing gets notPairing") {
    do { _ = try await pc.pair(address: hostAddr(), code: "482913", me: X, store: xStore); throw Failure("paired without a window") }
    catch PairingError.notPairing {}
    let l = await dial(port: H.port, params: PairTLS.pairingParameters())
    guard case .tls(.unpaired) = outcome(await l.next()) else { throw Failure("pairing PSK accepted with no window open") }
}

await run("pair, then connect") {
    let w = await H.openWindow()
    try expect(H.pairing.isOpen, "window not open")
    let rec = try await pc.pair(address: hostAddr(), code: PairingCode.formatted(w.code), me: X, store: xStore)
    try expect(rec.peerDeviceID == H.me.deviceID && rec.peerName == "Test Host", "client record")
    guard let hr = H.store.record(X.deviceID) else { throw Failure("no host record") }
    try expect(hr.peerMayControlMe, "host record should allow control")
    try expect(xStore.record(H.me.deviceID)?.peerMayControlMe == false, "client record should not allow control")
    try expect(keyBytes(try H.store.key(X.deviceID)) == keyBytes(try xStore.key(H.me.deviceID)), "keys differ")
    try expect(rec.addresses.contains { $0.kind == .bonjour && $0.host == "Test-Host.local" }, "P6 addresses missing")
    try expect(await until(2) { H.pairing.window?.state == .paired && !H.pairing.isOpen }, "window not in paired state")
    try expect(H.pairing.window?.peerName == "Client X", "window peer name")
    let (o, l) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: try xStore.key(H.me.deviceID))
    l.close()
    guard case .ack = o else { throw Failure("session: \(o)") }
}

await run("a paired device ID can't pair again: the host refuses at P1, its pair and the code survive") {
    // The host's user turned "can control" off for X; another pairing claiming X's ID must not undo that or swap the key.
    try H.store.update(X.deviceID) { $0.peerMayControlMe = false }
    defer { try? H.store.update(X.deviceID) { $0.peerMayControlMe = true } }
    let keyBefore = keyBytes(try H.store.key(X.deviceID))
    let w = await H.openWindow()
    defer { H.pairing.close() }
    // X's ID from a client with no record of H (so the host is the side that refuses).
    let fresh = FilePairStore(directory: root.appendingPathComponent("client-x-fresh"))
    do { _ = try await pc.pair(address: hostAddr(), code: w.code, me: X, store: fresh); throw Failure("a paired ID paired again") }
    catch PairingError.peerHasPairing {}
    // The same with a raw P1 (anyone can read X's ID from Bonjour): refused before SRP.
    let l = try await rawP1(port: H.port, clientID: X.deviceID)
    let e = stepError(await l.next())
    l.close()
    try expect(e == "alreadyPaired", "raw P1 with a paired ID got \(e ?? "nothing")")
    try expect(keyBytes(try H.store.key(X.deviceID)) == keyBefore, "the host's key for X changed")
    try expect(H.store.record(X.deviceID)?.peerMayControlMe == false, "can-control was turned back on")
    try expect(H.store.records().filter { $0.peerDeviceID == X.deviceID }.count == 1, "record count for X changed")
    try expect(fresh.records().isEmpty, "the refused client stored something")
    try expect(await until(2) { H.pairing.window?.state == .waiting && H.pairing.isOpen }, "the refusal used up the code")
}

await run("a host claiming a paired host's device ID is refused at P2, before the code is used") {
    // M copies H's device ID and name (both are in Bonjour TXT) and opens its own window.
    let M = TestHost(name: "Impostor", id: H.me)
    try await M.start()
    liveHosts.append(M)
    defer { M.stop(); liveHosts.removeAll { $0 === M } }
    let keyBefore = keyBytes(try xStore.key(H.me.deviceID))
    let recBefore = xStore.record(H.me.deviceID)
    let w = await M.openWindow()
    let mAddr = PeerAddress(kind: .manual, host: "127.0.0.1", port: M.port)
    do { _ = try await pc.pair(address: mAddr, code: w.code, me: X, store: xStore); throw Failure("the impostor replaced H") }
    catch PairingError.alreadyPaired(let name) { try expect(name == "Test Host", "error names \(name), not the existing pair") }
    try expect(keyBytes(try xStore.key(H.me.deviceID)) == keyBefore, "the client's key for H changed")
    try expect(xStore.record(H.me.deviceID) == recBefore && xStore.records().count == 1, "the client's record for H changed")
    try expect(M.store.record(X.deviceID) == nil, "the impostor stored a pair")
    try expect(await until(2) { M.pairing.window?.state == .waiting && M.pairing.isOpen }, "the refused exchange burned the code")
    // The code still works for a Mac that isn't paired with H.
    let z = identity("Client Z0"), zs = FilePairStore(directory: root.appendingPathComponent("client-z0"))
    _ = try await pc.pair(address: mAddr, code: w.code, me: z, store: zs)
    try expect(M.store.record(z.deviceID) != nil, "the code didn't pair after the refusal")
}

await run("cancel aborts the exchange: CancellationError at once, nothing stored, the code survives") {
    let S = TestHost(name: "Stalling Host")
    try await S.start()
    liveHosts.append(S)
    defer { S.stop(); liveHosts.removeAll { $0 === S } }
    S.pairingDelay = 1.5   // holds P1 that long before PairingHost sees it
    let w = await S.openWindow()
    let c = identity("Client C"), cs = FilePairStore(directory: root.appendingPathComponent("client-cancel"))
    let addr = PeerAddress(kind: .manual, host: "127.0.0.1", port: S.port)
    let task = Task { try await pc.pair(address: addr, code: w.code, me: c, store: cs) }
    try expect(await until(5) { S.pairingRequests > 0 }, "P1 never reached the host")
    let t0 = Date()
    task.cancel()
    do { _ = try await task.value; throw Failure("a cancelled pairing succeeded") } catch is CancellationError {}
    let dt = Date().timeIntervalSince(t0)
    try expect(dt < 0.5, "cancel took \(String(format: "%.2f", dt)) s")
    try await Task.sleep(nanoseconds: 2_500_000_000)   // past the hold: the host runs what it got
    try expect(cs.records().isEmpty, "the client stored a pair after cancel")
    try expect(S.store.record(c.deviceID) == nil, "the host stored a pair after cancel")
    // (The held connection was already closed when the harness handed it over, so the window may still show it
    // in progress until the exchange timeout; what matters is that the code wasn't used.)
    try expect(S.pairing.isOpen && S.pairing.window?.state != .wrongCode, "the cancelled exchange burned the code")
    // The pairing screen's limit: pairFirst over a stalled host gives .timeout after the limit, not after 35 s.
    let t1 = Date()
    do { _ = try await pc.pairFirst([addr], code: w.code, me: c, store: cs, limit: 0.5); throw Failure("pairFirst succeeded") }
    catch PairingError.timeout {}
    let dt1 = Date().timeIntervalSince(t1)
    try expect(dt1 < 1.2, "pairFirst's 0.5 s limit took \(String(format: "%.2f", dt1)) s")
    try await Task.sleep(nanoseconds: 2_500_000_000)
    try expect(cs.records().isEmpty && S.store.record(c.deviceID) == nil, "a pair was stored after the limit")
    // Cancel at assorted points of a real exchange: either it finished first (both sides paired) or nothing is stored.
    S.pairingDelay = 0
    for (i, ms) in [0, 5, 20, 60, 150].enumerated() {
        let d = identity("Client D\(i)"), ds = FilePairStore(directory: root.appendingPathComponent("client-cancel-\(i)"))
        let w2 = await S.openWindow()
        let t = Task { try await pc.pair(address: addr, code: w2.code, me: d, store: ds) }
        try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
        t.cancel()
        let r = await t.result
        try await Task.sleep(nanoseconds: 300_000_000)
        if case .failure(let e) = r, e is CancellationError {
            try expect(ds.records().isEmpty, "cancel at \(ms) ms: the client stored a pair")
        } else if case .failure(let e) = r {
            throw Failure("cancel at \(ms) ms: \(e)")
        } else {
            try expect(ds.records().count == 1, "cancel at \(ms) ms: success without a record")
        }
    }
}

await run("forward secrecy: on unless REMOTE_TLS_FS=0") {
    try expect(PairTLS.forwardSecrecy(environment: [:]), "unset should be on")
    try expect(PairTLS.forwardSecrecy(environment: ["REMOTE_TLS_FS": "1"]), "1 should be on")
    try expect(!PairTLS.forwardSecrecy(environment: ["REMOTE_TLS_FS": "0"]), "0 should be off")
}

await run("suites with the switch off: pairing 0xCCAC, paired 0xA8 or 0xCCAC as offered") {
    let key = try xStore.key(H.me.deviceID)
    let before = H.sessionSuites.count
    let (o1, l1) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key)
    let c1 = PairTLS.negotiatedSuite(l1.conn); l1.close()
    let (o2, l2) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key, forwardSecret: true)
    let c2 = PairTLS.negotiatedSuite(l2.conn); l2.close()
    guard case .ack = o1, case .ack = o2 else { throw Failure("sessions: \(o1), \(o2)") }
    let hs = Array(H.sessionSuites.dropFirst(before))
    try expect(c1 == 0x00A8 && c2 == 0xCCAC, "client side: \(hex(c1)) \(hex(c2))")
    try expect(hs == [0x00A8, 0xCCAC], "host side: \(hs.map { hex($0) })")
    // A pairing connection (the client checks it too).
    _ = H.pairing.open(); _ = await H.rebuildNow()
    let lp = await dial(port: H.port, params: PairTLS.pairingParameters())
    try await lp.ready()
    try expect(PairTLS.negotiatedSuite(lp.conn) == 0xCCAC, "pairing suite \(hex(PairTLS.negotiatedSuite(lp.conn)))")
    lp.close()
    H.pairing.close()
}

await run("host requires forward secrecy when the switch is on; a 0xA8 client is told why") {
    let key = try xStore.key(H.me.deviceID)
    PairTLS.forwardSecrecy = true
    defer { PairTLS.forwardSecrecy = false }
    let (o1, l1) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key, forwardSecret: false)
    let (o2, l2) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key, forwardSecret: true)
    l1.close(); l2.close()
    guard case .rejected(.forwardSecrecy) = o1 else { throw Failure("0xA8 with FS required: \(o1)") }
    guard case .ack = o2 else { throw Failure("0xCCAC with FS required: \(o2)") }
}

await run("pairing PSK over a non-forward-secret suite is refused") {
    _ = H.pairing.open(); _ = await H.rebuildNow()
    defer { H.pairing.close() }
    // Hand-built: the public pairing PSK with only 0xA8 offered.
    let tls = NWProtocolTLS.Options(), sec = tls.securityProtocolOptions
    let k = Data(SHA256.hash(data: Data("rremote pairing transport v1".utf8)))
    sec_protocol_options_add_pre_shared_key(sec, k.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData,
                                            Data("rr1-pair".utf8).withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(sec, tls_ciphersuite_t(rawValue: 0x00A8)!)
    sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
    let l = try await rawP1(port: H.port, params: NWParameters(tls: tls, tcp: .init()))
    guard case .rejected(.version) = outcome(await l.next()) else { throw Failure("a non-FS pairing connection got through") }
    try expect(H.pairing.window?.state == .waiting, "the window changed state")
}

await run("wrong code, then burned") {
    let w = await H.openWindow()
    let wrong = String(w.code.dropLast()) + String((Int(String(w.code.last!))! + 1) % 10)
    do { _ = try await pc.pair(address: hostAddr(), code: wrong, me: Y, store: yStore); throw Failure("a wrong code paired") }
    catch PairingError.wrongCode {}
    try expect(H.pairing.window?.state == .wrongCode && !H.pairing.isOpen, "window not wrongCode/closed")
    try expect(H.pairing.window?.peerAddress != nil, "no peer address for the wrong-code event")
    try expect(H.store.record(Y.deviceID) == nil && yStore.records().isEmpty, "something was stored")
    _ = await H.rebuildNow()
    do { _ = try await pc.pair(address: hostAddr(), code: w.code, me: Y, store: yStore); throw Failure("the burned code paired") }
    catch PairingError.notPairing {}
    let l = await dial(port: H.port, params: PairTLS.pairingParameters())
    guard case .tls(.unpaired) = outcome(await l.next()) else { throw Failure("pairing PSK still on the listener after the burn") }
    H.pairing.close()
}

await run("expired code") {
    let E = TestHost(name: "Expiring Host", lifetime: 1)
    try await E.start()
    liveHosts.append(E)
    defer { E.stop(); liveHosts.removeAll { $0 === E } }
    let w = E.pairing.open()
    try expect(await until(4) { E.pairing.window?.state == .expired }, "window didn't expire")
    try expect(!E.pairing.isOpen, "isOpen after expiry")
    _ = await E.rebuildNow()
    let l = await dial(port: E.port, params: PairTLS.pairingParameters())
    guard case .tls(.unpaired) = outcome(await l.next()) else { throw Failure("pairing PSK still on the listener after expiry") }
    let s = FilePairStore(directory: root.appendingPathComponent("client-e"))
    do { _ = try await pc.pair(address: PeerAddress(kind: .manual, host: "127.0.0.1", port: E.port), code: w.code, me: Y, store: s)
         throw Failure("an expired code paired") }
    catch PairingError.notPairing {}
}

await run("busy, and the slot is freed when the other exchange goes") {
    let w = await H.openWindow()
    try expect(H.pairing.isOpen, "window not open")
    let first = try await rawP1(port: H.port)
    guard stepError(await first.next()) == "step 2" else { throw Failure("no P2 for the first exchange") }
    do { _ = try await pc.pair(address: hostAddr(), code: w.code, me: Y, store: yStore); throw Failure("paired during another exchange") }
    catch PairingError.busy {}
    first.close()
    try expect(await until(2) { H.pairing.window?.state == .waiting && H.pairing.isOpen }, "window not back to waiting")
    let rec = try await pc.pair(address: hostAddr(), code: w.code, me: Y, store: yStore)
    try expect(rec.peerDeviceID == H.me.deviceID && H.store.record(Y.deviceID) != nil, "second client not paired")
}

await run("a frame pipelined after P1 aborts the exchange, the code survives") {
    let w = await H.openWindow()
    let l = try await rawP1(port: H.port)
    l.m.send(.pairSetup, Data(#"{"step":3}"#.utf8))   // without waiting for P2
    var closed = false
    for _ in 0..<3 {
        guard let ev = await l.next(3) else { break }
        if case .closed = ev { closed = true; break }
    }
    try expect(closed, "the host kept the pipelined exchange open")
    try expect(await until(2) { H.pairing.window?.state == .waiting && H.pairing.isOpen }, "the window didn't go back to waiting")
    let z = identity("Client Z"), zs = FilePairStore(directory: root.appendingPathComponent("client-z"))
    _ = try await pc.pair(address: hostAddr(), code: w.code, me: z, store: zs)
    try expect(H.store.record(z.deviceID) != nil, "the code didn't pair after the aborted exchange")
    try H.store.remove(z.deviceID)
}

await run("burned code refused within an already-open TLS session (notPairing)") {
    let w = await H.openWindow()
    let held = await dial(port: H.port, params: PairTLS.pairingParameters())
    try await held.ready()
    let wrong = String(w.code.dropLast()) + String((Int(String(w.code.last!))! + 1) % 10)
    let z = identity("Client Z2"), zs = FilePairStore(directory: root.appendingPathComponent("client-z2"))
    do { _ = try await pc.pair(address: hostAddr(), code: wrong, me: z, store: zs); throw Failure("a wrong code paired") }
    catch PairingError.wrongCode {}
    held.m.send(.pairSetup, Data(#"{"step":1,"v":1,"clientID":"\#(z.deviceID)"}"#.utf8))
    let e = stepError(await held.next())
    held.close()
    try expect(e == "notPairing", "P1 on a held link after the burn got \(e ?? "nothing")")
    H.pairing.close()
}

await run("exchange timeout before P3 keeps the code") {
    let T = TestHost(name: "Timeout Host")
    try await T.start()
    liveHosts.append(T)
    defer { T.stop(); liveHosts.removeAll { $0 === T } }
    T.pairing.exchangeTimeout = 1
    _ = await T.openWindow()
    let l = try await rawP1(port: T.port)
    guard stepError(await l.next()) == "step 2" else { throw Failure("no P2") }
    guard case .closed = await l.next(3) else { throw Failure("the host didn't abort the stalled exchange") }
    try expect(await until(2) { T.pairing.window?.state == .waiting && T.pairing.isOpen }, "code burned by a timeout before P3")
}

await run("proof replay across sessions") {
    let key = try xStore.key(H.me.deviceID)
    let l1 = await dial(port: H.port, params: PairTLS.sessionParameters(me: X, host: H.me.deviceID, pairKey: key))
    try await l1.ready()
    guard let p = PairTLS.helloProof(l1.conn, me: X, host: H.me.deviceID, pairKey: key) else { throw Failure("no proof") }
    l1.m.sendJSON(.hello, hello(deviceID: X.deviceID, proof: p))
    guard case .ack = outcome(await l1.next()) else { throw Failure("the original hello failed") }
    let (o, l2) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key, proof: p)
    l1.close(); l2.close()
    guard case .rejected(.badProof) = o else { throw Failure("replayed proof: \(o)") }
}

await run("impersonation: X's key, Y's device ID") {
    let key = try xStore.key(H.me.deviceID)
    let (o, l) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key, claim: Y)
    l.close()
    guard case .rejected(.badProof) = o else { throw Failure("impersonation: \(o)") }
}

await run("unknown device gets -9864 (unpaired); a wrong key gets bad MAC (badKey)") {
    let (o1, l1) = await pairedHello(port: H.port, me: identity("Stranger"), host: H.me.deviceID, key: SymmetricKey(size: .bits256))
    let (o2, l2) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: SymmetricKey(size: .bits256))
    l1.close(); l2.close()
    guard case .tls(.unpaired) = o1 else { throw Failure("unknown device: \(o1)") }
    guard case .tls(.badKey) = o2 else { throw Failure("wrong key: \(o2)") }
}

await run("pre-auth frame cap (64 KB), lifted after authentication") {
    let key = try xStore.key(H.me.deviceID)
    let l = await dial(port: H.port, params: PairTLS.sessionParameters(me: X, host: H.me.deviceID, pairKey: key))
    try await l.ready()
    l.m.send(.hello, Data(repeating: 0x20, count: 100_000))
    switch await l.next() {
    case .closed(.eof), .closed(.network), .closed(.tls): break
    case let ev: throw Failure("a 100 KB first frame wasn't closed: \(String(describing: ev))")
    }
    let (o, s) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key)
    guard case .ack = o else { throw Failure("hello: \(o)") }
    s.m.send(.filler, Data(repeating: 0, count: 1 << 20))
    s.m.send(.ping, Data(repeating: 1, count: 8))
    guard case .msg(.pong, _) = await s.next() else { throw Failure("a 1 MB frame after authentication closed the session") }
    s.close()
}

await run("toggle can-control off: live session closes, reconnect gets notAllowed") {
    let key = try xStore.key(H.me.deviceID)
    let (o, live) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key)
    guard case .ack = o else { throw Failure("hello: \(o)") }
    let t0 = Date()
    try H.store.update(X.deviceID) { $0.peerMayControlMe = false }
    guard case .closed = await live.next(2) else { throw Failure("the live session wasn't closed") }
    let dt = Date().timeIntervalSince(t0)
    try expect(dt < 1, "the live session took \(String(format: "%.2f", dt)) s to close")
    let (o2, l2) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key)
    l2.close()
    guard case .rejected(.notAllowed) = o2 else { throw Failure("reconnect: \(o2)") }
    try H.store.update(X.deviceID) { $0.peerMayControlMe = true }
}

await run("listener rebuilds keep live sessions") {
    let (o, live) = await pairedHello(port: H.port, me: Y, host: H.me.deviceID, key: try yStore.key(H.me.deviceID))
    guard case .ack = o else { throw Failure("hello: \(o)") }
    let n = H.rebuilds
    for _ in 0..<3 { _ = H.pairing.open(); _ = await H.rebuildNow(); H.pairing.close(); _ = await H.rebuildNow() }
    try expect(H.rebuilds >= n + 6, "rebuilds didn't happen")
    live.m.send(.ping, Data(repeating: 2, count: 8))
    guard case .msg(.pong, _) = await live.next() else { throw Failure("the session died across rebuilds") }
    live.close()
}

await run("revoke on the host: live session closes within 1 s, reconnect is unpaired") {
    let key = try yStore.key(H.me.deviceID)
    let (o, live) = await pairedHello(port: H.port, me: Y, host: H.me.deviceID, key: key)
    guard case .ack = o else { throw Failure("hello: \(o)") }
    let t0 = Date()
    try H.store.remove(Y.deviceID)
    guard case .closed = await live.next(2) else { throw Failure("the live session wasn't closed") }
    let dt = Date().timeIntervalSince(t0)
    try expect(dt < 1, "the live session took \(String(format: "%.2f", dt)) s to close")
    let (o2, l2) = await pairedHello(port: H.port, me: Y, host: H.me.deviceID, key: key)
    l2.close()
    guard case .tls(.unpaired) = o2 else { throw Failure("reconnect with a revoked key: \(o2)") }
}

await run("revoke on the client: unpair reaches the host") {
    let key = try xStore.key(H.me.deviceID)
    guard let rec = xStore.record(H.me.deviceID) else { throw Failure("no client record") }
    await pc.unpair(rec, me: X, store: xStore)
    try expect(H.store.record(X.deviceID) == nil, "the host still has the record")
    try expect(xStore.record(H.me.deviceID) == nil, "the client still has the record")
    _ = await H.rebuildNow()
    let (o2, l2) = await pairedHello(port: H.port, me: X, host: H.me.deviceID, key: key)
    l2.close()
    guard case .tls(.unpaired) = o2 else { throw Failure("reconnect after unpair: \(o2)") }
}

await run("unpair with a bad proof is refused") {
    // Pair X again, then send an unpair whose proof is from a different session.
    let w = await H.openWindow()
    _ = try await pc.pair(address: hostAddr(), code: w.code, me: X, store: xStore)
    let key = try xStore.key(H.me.deviceID)
    let l = await dial(port: H.port, params: PairTLS.sessionParameters(me: X, host: H.me.deviceID, pairKey: key))
    try await l.ready()
    l.m.sendJSON(.unpair, UnpairMsg(deviceID: X.deviceID, proof: Data(repeating: 7, count: 32).base64EncodedString()))
    guard case .rejected(.badProof) = outcome(await l.next()) else { throw Failure("a bad unpair proof wasn't refused") }
    try expect(H.store.record(X.deviceID) != nil, "a bad unpair removed the record")
}

await run("a hello without a device ID or proof is refused, even over a paired TLS session") {
    let k = try xStore.key(H.me.deviceID)
    for h in [hello(), hello(deviceID: X.deviceID)] {
        let l = await dial(port: H.port, params: PairTLS.sessionParameters(me: X, host: H.me.deviceID, pairKey: k))
        try await l.ready()
        l.m.sendJSON(.hello, h)
        let o = outcome(await l.next()); l.close()
        guard case .rejected(.badProof) = o else { throw Failure("hello deviceID=\(h.deviceID ?? "nil") without a proof: \(o)") }
    }
}

await clipboardCases()   // ClipboardTests.swift

H.stop()
try? FileManager.default.removeItem(at: root)

let failed = results.filter { $0.1 != nil }
print("\(results.count - failed.count)/\(results.count) passed" + (failed.isEmpty ? "" : "; failed: " + failed.map { $0.0 }.joined(separator: ", ")))
exit(failed.isEmpty ? 0 : 1)
