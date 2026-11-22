import Foundation
import CryptoKit
import Shared

/// The host's pairing window as the UI shows it. `code` is secret: never log it or this struct.
public struct PairingWindowInfo: Codable, Equatable, Sendable {
    public var code: String              // "482913"
    public var expires: Date
    public var state: State
    public enum State: String, Codable, Sendable { case waiting, inProgress, paired, wrongCode, expired, closed }
    public var peerName: String?
    public var peerAddress: String?
    /// The new pair's device ID, once `state == .paired` (the success screen finds the record by it).
    public var peerDeviceID: String?
    /// The new pair's kind, with peerDeviceID (the success screen's icon).
    public var peerKind: MacKind?
    /// Memberwise, for fakes.
    public init(code: String, expires: Date, state: State, peerName: String? = nil, peerAddress: String? = nil,
                peerDeviceID: String? = nil, peerKind: MacKind? = nil) {
        self.code = code; self.expires = expires; self.state = state; self.peerName = peerName; self.peerAddress = peerAddress
        self.peerDeviceID = peerDeviceID; self.peerKind = peerKind
    }
}

/// One pairing window at a time, one exchange at a time (docs/PAIRING.md, "The code and the window").
/// The window closes on the first of: `lifetime`, the first P3 (right or wrong), success, close().
/// The helper owns the instance; it rebuilds the listener whenever `isOpen` changes (see onChange).
/// Thread-safe; callbacks go to the queue last passed to handle() (`callbackQueue` until then).
public final class PairingHost: @unchecked Sendable {
    private let store: PairStore
    private let me: DeviceIdentity
    private let lifetime: TimeInterval
    private let lock = NSLock()

    /// Called with the window after every change, or nil after close(). Check `isOpen` here to rebuild the listener
    /// (the pairing PSK must go as soon as the code is burned or expires).
    public var onChange: ((PairingWindowInfo?) -> Void)?
    /// A one-line event for the host's UI (on `callbackQueue`), e.g. a pairing refused because the peer is paired.
    public var onEvent: ((String) -> Void)?
    /// Where onChange runs. handle() sets it to its queue.
    public var callbackQueue: DispatchQueue = .main
    /// Sent to the client in P6: the public port and any tailnet names/IPs (the helper fills these in from Discovery).
    /// The Bonjour name (LocalHostName.local) is always added.
    public var port: UInt16 = defaultPort
    public var extraAddresses: [PeerAddress] = []
    /// A whole exchange must finish within this long of P1.
    public var exchangeTimeout: TimeInterval = 30
    /// P3 must follow P2 within this long (the client has the code before it dials, so P3 comes at once). A P1
    /// that goes no further holds the one exchange slot only this long, and the host's UI hears of it.
    public var p3Timeout: TimeInterval = 8

    private var info: PairingWindowInfo?
    private var burned = false
    private var expiryTimer: DispatchSourceTimer?
    private var active: Active?

    private final class Active {
        let conn: MsgConn
        let exchange: HostPairExchange
        let peerAddress: String
        let started = Date()
        let queue: DispatchQueue
        var timer: DispatchSourceTimer?
        /// A message is with the SRP worker (guarded by PairingHost.lock). The client must wait for each reply, so
        /// a frame arriving meanwhile is a protocol violation and ends the exchange.
        var inFlight = false
        /// P2 has gone out: the next frame is P3 and burns the code (guarded by PairingHost.lock).
        var sentP2 = false
        init(conn: MsgConn, exchange: HostPairExchange, peerAddress: String, queue: DispatchQueue) {
            self.conn = conn; self.exchange = exchange; self.peerAddress = peerAddress; self.queue = queue
        }
    }

    public init(store: PairStore, me: DeviceIdentity, lifetime: TimeInterval = 300) {
        self.store = store; self.me = me; self.lifetime = lifetime
    }

    /// A code is live: a new P1 can start an exchange. False once the code is burned (first P3), expired or closed.
    public var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return openLocked
    }

    /// The current (or last) window, nil after close().
    public var window: PairingWindowInfo? { lock.lock(); defer { lock.unlock() }; return info }

    private var openLocked: Bool {
        guard let info, !burned, info.expires > Date() else { return false }
        return info.state == .waiting || info.state == .inProgress
    }

    /// New code; replaces any open window (and aborts its exchange).
    public func open() -> PairingWindowInfo {
        lock.lock()
        let old = active; active = nil
        let w = PairingWindowInfo(code: PairingCode.generate(), expires: Date().addingTimeInterval(lifetime), state: .waiting)
        info = w
        burned = false
        expiryTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        t.schedule(deadline: .now() + lifetime)
        t.setEventHandler { [weak self] in self?.expire(w.code) }
        expiryTimer = t
        t.resume()
        lock.unlock()
        abort(old, "window replaced")
        notify(w)
        return w
    }

    public func close() {
        lock.lock()
        let old = active; active = nil
        let had = info != nil
        info = nil
        burned = false
        expiryTimer?.cancel(); expiryTimer = nil
        lock.unlock()
        abort(old, "window closed")
        if had { notify(nil) }
    }

    /// Takes over a connection whose first message was a pairSetup (HostAuthenticator said .pairing). Replies
    /// notPairing/expired when no code is live and busy during another exchange, then closes.
    public func handle(_ conn: MsgConn, firstPayload: Data, peerAddress: String, queue: DispatchQueue) {
        lock.lock()
        callbackQueue = queue
        let refusal: String?
        if active != nil {
            refusal = "busy"
        } else if !openLocked {
            refusal = info?.state == .expired || (info.map { $0.expires <= Date() } ?? false) ? "expired" : "notPairing"
        } else {
            refusal = nil
        }
        if let refusal {
            lock.unlock()
            log("pairing: refused a request from \(peerAddress): \(refusal)")
            conn.sendThenClose(.pairSetup, HostPairExchange.errorReply(step: 2, refusal), reason: .local("pairing: \(refusal)"),
                               "pairing: \(refusal)")
            return
        }
        var addrs = [PeerAddress(kind: .bonjour, host: me.localHostName + ".local", port: port)]
        for a in extraAddresses where !addrs.contains(a) { addrs.append(a) }
        let a = Active(conn: conn, exchange: HostPairExchange(me: me, code: info!.code, port: port, addresses: addrs,
                                                              existing: { [store] in store.record($0) }),
                       peerAddress: peerAddress, queue: queue)
        active = a
        info!.state = .inProgress
        info!.peerAddress = peerAddress
        info!.peerName = nil
        info!.peerDeviceID = nil
        info!.peerKind = nil
        let snapshot = info
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + exchangeTimeout)
        t.setEventHandler { [weak self, weak a] in
            guard let self, let a else { return }
            let beforeP3: Bool = { self.lock.lock(); defer { self.lock.unlock() }; return a.sentP2 && !self.burned && self.active === a }()
            log("pairing: exchange with \(a.peerAddress) timed out" + (beforeP3 ? " (no code after P2)" : ""))
            if beforeP3 {
                a.queue.async { [weak self] in
                    self?.onEvent?("A pairing request from \(a.peerAddress) stopped before a code was entered.")
                }
            }
            self.finish(a, close: "timeout")
        }
        a.timer = t
        t.resume()
        lock.unlock()

        let prevClose = conn.onClose
        conn.onClose = { [weak self, weak a] why in
            if let self, let a { self.finish(a, close: "connection closed: \(why)") }
            prevClose?(why)
        }
        conn.onMessage = { [weak self, weak a] t, d in
            guard let self, let a else { return }
            guard t == .pairSetup else { self.finish(a, close: "unexpected message \(t)"); return }
            self.receive(a, d)
        }
        log("pairing: request from \(peerAddress)")
        notify(snapshot)
        receive(a, firstPayload)
    }

    // MARK: Internals

    private func receive(_ a: Active, _ payload: Data) {
        lock.lock()
        guard active === a else { lock.unlock(); return }
        if a.inFlight {
            lock.unlock()
            log("pairing: aborted exchange with \(a.peerAddress): a message arrived before the reply")
            finish(a, close: "pipelined message")
            return
        }
        a.inFlight = true
        // The code is burned by the first frame after P2 (P3), before it is even parsed.
        var snapshot: PairingWindowInfo?
        if a.sentP2 && !burned {
            // P3: back to the whole-exchange deadline.
            a.timer?.schedule(deadline: .now() + max(0.1, exchangeTimeout - Date().timeIntervalSince(a.started)))
            burned = true
            expiryTimer?.cancel(); expiryTimer = nil
            snapshot = info
        }
        lock.unlock()
        if let snapshot { notify(snapshot) }   // isOpen is now false: the listener drops the pairing PSK

        // SRP math takes tens of ms (more in debug builds): off the connection's queue.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let step = a.exchange.receive(payload)
            a.queue.async { self?.act(a, step) }
        }
    }

    private func act(_ a: Active, _ step: HostPairStep) {
        lock.lock()
        guard active === a else { lock.unlock(); return }
        a.inFlight = false
        var isP2 = false
        if case .reply = step, !a.sentP2 { a.sentP2 = true; isP2 = true }   // the first reply is P2
        if isP2 {
            a.timer?.schedule(deadline: .now() + min(p3Timeout, max(0.1, exchangeTimeout - Date().timeIntervalSince(a.started))))
        }
        lock.unlock()
        switch step {
        case .reply(let d):
            a.conn.send(.pairSetup, d)
        case .refuse(let d):
            if let old = a.exchange.refusedExisting {
                log("pairing: refused \(a.peerAddress): \(old.peerName) (\(old.peerDeviceID)) is already paired; unpair it to pair again")
                a.queue.async { [weak self] in self?.onEvent?("\(old.peerName) tried to pair again from \(a.peerAddress), but it is already paired. To pair it again, unpair it in Settings › Paired Macs first.") }
            }
            a.conn.sendThenClose(.pairSetup, d, reason: .local("pairing: refused"), "pairing: refused")
            finish(a, close: nil)
        case .wrongCode(let d):
            log("pairing: wrong code from \(a.peerAddress)")
            a.conn.sendThenClose(.pairSetup, d, reason: .local("pairing: wrong code"), "pairing: wrong code")
            finish(a, close: nil, state: .wrongCode)
        case .commit(let record, let key, let reply):
            do {
                try store.insertNew(record, key: key)   // never replaces an existing pair (checked at P1 too)
            } catch {
                log("pairing: cannot store the pairing: \(error)")
                finish(a, close: "store failed")
                return
            }
            log("pairing: paired with \(record.peerName) (\(record.peerDeviceID)) from \(a.peerAddress)")
            a.conn.sendThenClose(.pairSetup, reply, reason: .local("pairing: done"), "pairing: done")
            finish(a, close: nil, state: .paired, peerName: record.peerName, peerDeviceID: record.peerDeviceID,
                   peerKind: record.kind)
        case .fail(let why):
            log("pairing: aborted exchange with \(a.peerAddress): \(why)")
            finish(a, close: why)
        }
    }

    private func isActive(_ a: Active) -> Bool { lock.lock(); defer { lock.unlock() }; return active === a }

    /// Ends exchange `a` (no-op if it isn't the current one), closing its connection with `close` unless nil (the
    /// caller already sent a last reply with sendThenClose). Before the code was burned the window stays open;
    /// after, it ends in `state` (wrongCode unless given).
    private func finish(_ a: Active, close why: String?, state: PairingWindowInfo.State? = nil, peerName: String? = nil,
                        peerDeviceID: String? = nil, peerKind: MacKind? = nil) {
        lock.lock()
        guard active === a else { lock.unlock(); return }
        active = nil
        a.timer?.cancel(); a.timer = nil
        if info != nil {
            if let state {
                info!.state = state
            } else if burned {
                info!.state = .wrongCode
            } else {
                info!.state = info!.expires > Date() ? .waiting : .expired
                info!.peerAddress = nil
            }
            if let peerName { info!.peerName = peerName }
            info!.peerDeviceID = peerDeviceID
            info!.peerKind = peerKind
        }
        let snapshot = info
        lock.unlock()
        if let why { a.conn.close("pairing: \(why)") }
        notify(snapshot)
    }

    private func abort(_ a: Active?, _ why: String) {
        guard let a else { return }
        a.timer?.cancel()
        a.queue.async { a.conn.close("pairing: \(why)") }
    }

    private func expire(_ code: String) {
        lock.lock()
        guard var w = info, w.code == code, !burned, w.state == .waiting || w.state == .inProgress else { lock.unlock(); return }
        w.state = .expired
        info = w
        expiryTimer = nil
        let old = active; active = nil
        lock.unlock()
        log("pairing: code expired")
        abort(old, "code expired")
        notify(w)
    }

    private func notify(_ w: PairingWindowInfo?) {
        let q: DispatchQueue = { lock.lock(); defer { lock.unlock() }; return callbackQueue }()
        q.async { [weak self] in self?.onChange?(w) }
    }
}
