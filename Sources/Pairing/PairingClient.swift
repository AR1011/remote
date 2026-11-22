import Foundation
import Network
import CryptoKit
import Shared

public enum PairingError: Error, Equatable, Sendable {
    case wrongCode, notPairing, busy, expired, version, unreachable(String), protocolError(String), timeout
    /// The host claims a device ID this Mac already has a pair record for (named here). Pairing never replaces a
    /// pair: unpair that one first.
    case alreadyPaired(String)
    /// The host already has a pair record for this Mac and refused (unpair this Mac on the host first).
    case peerHasPairing
}

public protocol PairingConnecting: Sendable {
    func pair(address: PeerAddress, code: String, me: DeviceIdentity, store: PairStore) async throws -> PairRecord
    /// Best-effort notify (5 s), THEN local removal.
    func unpair(_ record: PairRecord, me: DeviceIdentity, store: PairStore) async
}

extension PairingConnecting {
    /// What the pairing screen runs: `addresses` in turn (one guess, but an address that can't be reached never saw
    /// it, so `.unreachable` goes on to the next), all within `limit` seconds (`.timeout` after that). Cancelling the
    /// calling task, or the limit, aborts the exchange in flight: nothing is stored after that.
    public func pairFirst(_ addresses: [PeerAddress], code: String, me: DeviceIdentity, store: PairStore,
                          limit: TimeInterval) async throws -> (PairRecord, PeerAddress) {
        try await withThrowingTaskGroup(of: (PairRecord, PeerAddress).self) { g in
            g.addTask {
                var last: Error = PairingError.unreachable("no address")
                for a in addresses {
                    try Task.checkCancellation()
                    do { return (try await self.pair(address: a, code: code, me: me, store: store), a) }
                    catch let e as PairingError {
                        if case .unreachable = e { last = e; continue }
                        throw e
                    }
                }
                throw last
            }
            g.addTask { try await Task.sleep(nanoseconds: UInt64(limit * 1e9)); throw PairingError.timeout }
            defer { g.cancelAll() }   // the loser is cancelled, and pair() honours that: the group returns at once
            return try await g.next()!
        }
    }
}

/// The Mac that types the code. The UI calls it.
public struct PairingClient: PairingConnecting {
    /// The whole pairing, TLS included. The host allows 30 s from P1.
    public var timeout: TimeInterval = 35
    /// The unpair notification budget, over all of the record's addresses.
    public var unpairTimeout: TimeInterval = 5

    public init() {}

    /// Pairs with the Mac at `address`. On success the record (peerMayControlMe false) and the key are in `store`.
    /// Cancelling the task closes the connection and throws CancellationError; nothing is stored after that.
    public func pair(address: PeerAddress, code: String, me: DeviceIdentity, store: PairStore) async throws -> PairRecord {
        guard let code = PairingCode.normalize(code) else { throw PairingError.wrongCode }
        try Task.checkCancellation()
        let run = PairRun(address: address, code: code, me: me, store: store, timeout: timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in run.start { cont.resume(with: $0) } }
        } onCancel: {
            run.cancel()
        }
    }

    public func unpair(_ record: PairRecord, me: DeviceIdentity, store: PairStore) async {
        let told = await notifyUnpair(record, me: me, store: store)
        log("unpair \(record.peerName): \(told ? "the peer removed us too" : "the peer wasn't reached"); removing locally")
        do { try store.remove(record.peerDeviceID) } catch { log("unpair: cannot remove the pairing: \(error)") }
    }

    /// Tells the peer (if it hosts and is reachable) to drop us: an authenticated `unpair` to each address in turn,
    /// within `unpairTimeout` in total. True once one host acknowledged. Doesn't touch the store.
    public func notifyUnpair(_ record: PairRecord, me: DeviceIdentity, store: PairStore) async -> Bool {
        guard let key = try? store.key(record.peerDeviceID) else { return false }
        var addrs: [PeerAddress] = []
        for a in [record.lastAddress].compactMap({ $0 }) + record.addresses where !addrs.contains(a) { addrs.append(a) }
        let deadline = Date().addingTimeInterval(unpairTimeout)
        for a in addrs {
            let left = deadline.timeIntervalSinceNow
            guard left > 0.05 else { break }
            let ok = await withCheckedContinuation { cont in
                UnpairRun(address: a, record: record, me: me, key: key, timeout: left).start { cont.resume(returning: $0) }
            }
            if ok { return true }
        }
        return false
    }
}

private func endpoint(_ a: PeerAddress) -> NWEndpoint {
    .hostPort(host: NWEndpoint.Host(a.host), port: NWEndpoint.Port(rawValue: a.port) ?? NWEndpoint.Port(rawValue: defaultPort)!)
}

/// One pairing attempt: TLS with the pairing PSK, then the ClientPairExchange over a MsgConn. Everything runs on `q`.
private final class PairRun: @unchecked Sendable {
    let q = DispatchQueue(label: "pairing-client")
    let address: PeerAddress
    let store: PairStore
    let timeout: TimeInterval
    let exchange: ClientPairExchange
    var conn: MsgConn?
    var done: ((Result<PairRecord, Error>) -> Void)?
    var timer: DispatchSourceTimer?
    var keepAlive: PairRun?
    var sentP1 = false
    var redials = 0
    /// Messages handed to the SRP worker and not yet acted on. A close that arrives meanwhile (the host sends its
    /// last reply, e.g. wrongCode or busy, and closes) waits for them, so the reply wins.
    var processing = 0
    var deferredClose: CloseReason?
    /// Set by cancel() (on q). start() checks it: the cancel can arrive before start's block runs.
    var cancelled = false

    init(address: PeerAddress, code: String, me: DeviceIdentity, store: PairStore, timeout: TimeInterval) {
        self.address = address; self.store = store; self.timeout = timeout
        exchange = ClientPairExchange(me: me, code: code, dialed: address, existing: { [store] in store.record($0) })
    }

    func start(_ done: @escaping (Result<PairRecord, Error>) -> Void) {
        q.async { [self] in
            if cancelled { done(.failure(CancellationError())); return }
            self.done = done
            keepAlive = self   // until finish()
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now() + timeout)
            t.setEventHandler { [weak self] in self?.finish(.failure(PairingError.timeout)) }
            timer = t
            t.resume()
            dial()
        }
    }

    /// Any thread. Ends the run now with CancellationError; a result still in the SRP worker is dropped (the store
    /// is only written on q while `done` is set, and finish clears it).
    func cancel() {
        q.async { [self] in
            cancelled = true
            finish(.failure(CancellationError()))
        }
    }

    private func dial() {
        let c = MsgConn(NWConnection(to: endpoint(address), using: PairTLS.pairingParameters()), queue: q)
        c.retryWhileWaiting = false
        conn = c
        c.onCloseReason = { [weak self, weak c] r in
            guard let self, let c, c === self.conn else { return }
            self.closed(r)
        }
        c.onMessage = { [weak self] t, d in self?.message(t, d) }
        c.start { [weak self] in self?.ready() }
    }

    private func ready() {
        guard let c = conn else { return }
        guard PairTLS.negotiatedSuiteAllowed(c.conn, pairing: true) else {
            finish(.failure(PairingError.protocolError("the pairing connection isn't forward secret")))
            return
        }
        sentP1 = true
        c.send(.pairSetup, exchange.start())
    }

    private func message(_ t: MsgType, _ d: Data) {
        guard done != nil else { return }
        guard t == .pairSetup else { finish(.failure(PairingError.protocolError("unexpected message \(t)"))); return }
        // The host sends one message per step and waits; a second one before we replied is a protocol violation.
        guard processing == 0 else { finish(.failure(PairingError.protocolError("the host sent two messages at once"))); return }
        // SRP math (tens of ms) off the connection queue; messages can't overlap, the host waits for each reply.
        processing += 1
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let r = Result { try exchange.receive(d) }
            q.async { [self] in
                processing -= 1
                defer { if processing == 0, let c = deferredClose { deferredClose = nil; closed(c) } }
                guard done != nil else { return }
                switch r {
                case .success(.send(let p)): conn?.send(.pairSetup, p)
                case .success(.done(let rec, let key)):
                    do {
                        try store.insertNew(rec, key: key)
                        finish(.success(rec))
                    } catch PairStoreError.exists(let name) {
                        finish(.failure(PairingError.alreadyPaired(name)))
                    } catch {
                        finish(.failure(PairingError.protocolError("cannot store the pairing: \(error)")))
                    }
                case .failure(let e): finish(.failure(e))
                }
            }
        }
    }

    private func closed(_ r: CloseReason) {
        guard done != nil else { return }
        if processing > 0 { deferredClose = r; return }
        if !sentP1, redials < 3, PairTLS.isRebuildRace(r) {
            // The host was rebuilding its listener (it just opened the window): dial again.
            redials += 1
            q.asyncAfter(deadline: .now() + 0.15) { [weak self] in if self?.done != nil { self?.dial() } }
            return
        }
        let e: PairingError
        switch r {
        case .tls(let err):
            // -9864: the listener has no pairing PSK, so no window is open.
            e = PairTLS.classify(err) == .unpaired ? .notPairing : .protocolError("TLS: \(err)")
        case .network(let err): e = .unreachable("\(err)")
        case .rejected(let why): e = why == .busy ? .busy : why == .version ? .version : .protocolError("rejected: \(why.rawValue)")
        case .eof: e = .protocolError("the host closed the connection")
        case .local(let why): e = .protocolError(why)
        }
        finish(.failure(e))
    }

    private func finish(_ r: Result<PairRecord, Error>) {
        guard let d = done else { return }
        done = nil
        defer { keepAlive = nil }
        timer?.cancel(); timer = nil
        conn?.onCloseReason = nil
        conn?.close("pairing finished")
        conn = nil
        d(r)
    }
}

/// One unpair notification to one address.
private final class UnpairRun: @unchecked Sendable {
    let q = DispatchQueue(label: "unpair-client")
    let address: PeerAddress
    let record: PairRecord
    let me: DeviceIdentity
    let key: SymmetricKey
    let timeout: TimeInterval
    var conn: MsgConn?
    var done: ((Bool) -> Void)?
    var keepAlive: UnpairRun?
    var redials = 0

    init(address: PeerAddress, record: PairRecord, me: DeviceIdentity, key: SymmetricKey, timeout: TimeInterval) {
        self.address = address; self.record = record; self.me = me; self.key = key; self.timeout = timeout
    }

    func start(_ done: @escaping (Bool) -> Void) {
        q.async { [self] in
            self.done = done
            keepAlive = self   // until finish()
            q.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(false) }
            dial()
        }
    }

    private func dial() {
        let params = PairTLS.sessionParameters(me: me, host: record.peerDeviceID, pairKey: key)
        let c = MsgConn(NWConnection(to: endpoint(address), using: params), queue: q)
        c.retryWhileWaiting = false
        conn = c
        var ready = false
        c.onCloseReason = { [weak self, weak c] r in
            guard let self, let c, c === self.conn, self.done != nil else { return }
            if !ready, self.redials < 2, PairTLS.isRebuildRace(r) {
                self.redials += 1
                self.q.asyncAfter(deadline: .now() + 0.15) { [weak self] in if self?.done != nil { self?.dial() } }
                return
            }
            self.finish(false)
        }
        c.onMessage = { [weak self] t, _ in if t == .unpairAck { self?.finish(true) } }
        c.start { [weak self] in
            ready = true
            guard let self, let c = self.conn,
                  let proof = PairTLS.helloProof(c.conn, me: self.me, host: self.record.peerDeviceID, pairKey: self.key)
            else { self?.finish(false); return }
            c.sendJSON(.unpair, UnpairMsg(deviceID: self.me.deviceID, proof: proof))
        }
    }

    private func finish(_ ok: Bool) {
        guard let d = done else { return }
        done = nil
        defer { keepAlive = nil }
        conn?.onCloseReason = nil
        conn?.close("unpair finished")
        conn = nil
        d(ok)
    }
}
