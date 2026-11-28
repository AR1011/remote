import Foundation
import AppKit
import Network
import CryptoKit
import Shared
import Pairing
import Discovery
import HostServiceAPI

// The helper's control plane: the inner TLS listener and its rebuilds, session admission, the pairing window,
// revocation, Bonjour, and the status snapshot the UI sees over XPC (HostXPCServer.swift).
// Main queue, except where marked hostQueue. See docs/PAIRING.md, "Sessions".

/// A connection that hasn't sent a valid first message yet. It routes MsgConn's callbacks (hostQueue) so the
/// Session can take over the same MsgConn later without losing messages that arrive in between.
final class PendingConn {
    let msg: MsgConn
    /// The client's address (through the relay the endpoint itself is 127.0.0.1).
    let address: String
    var decided = false
    var timer: DispatchSourceTimer?
    /// hostQueue. When it was accepted, and whether its TLS handshake has finished.
    let since = Date()
    var tlsReady = false
    var firstMessage: ((PendingConn, MsgType, Data) -> Void)?
    var onPreAuthClose: ((PendingConn) -> Void)?
    private var target: ((MsgType, Data) -> Void)?
    private var closeTarget: ((String) -> Void)?
    private var buffer: [(MsgType, Data)] = []
    private var closedWhy: String?

    init(_ c: NWConnection) {
        msg = MsgConn(c, queue: hostQueue, maxPreAuthLength: 64 << 10)
        address = Relay.describe(c.endpoint)
        msg.onMessage = { [self] t, d in route(t, d) }
        // MsgConn calls onClose on whatever thread called close() (main, for a disconnect or a revoke); the router's
        // state lives on hostQueue, where messages are routed, so handle it there.
        msg.onClose = { [self] why in
            hostQueue.async { [self] in
                closedWhy = why
                timer?.cancel()
                if !decided { log("pre-auth connection from \(address) closed: \(why)"); onPreAuthClose?(self) }
                closeTarget?(why)
                msg.onMessage = nil; msg.onClose = nil   // break the cycle
            }
        }
    }

    /// The host part of the address, without the port.
    var host: String {
        guard let r = address.range(of: ":", options: .backwards) else { return address }
        return String(address[..<r.lowerBound])
    }

    private func route(_ t: MsgType, _ d: Data) {
        if !decided {
            decided = true
            timer?.cancel()
            firstMessage?(self, t, d)
        } else if let target {
            target(t, d)
        } else {
            buffer.append((t, d))
        }
    }

    /// hostQueue. Hands the connection to its new owner; replays what arrived meanwhile.
    func attach(onMessage: @escaping (MsgType, Data) -> Void, onClose: @escaping (String) -> Void) {
        target = onMessage
        closeTarget = onClose
        buffer.forEach { onMessage($0.0, $0.1) }
        buffer = []
        if let why = closedWhy { onClose(why) }
    }
}

final class HostController {
    static var shared: HostController!

    let provider: HostProvider
    private var pairing: PairingWindowing!
    private(set) var pairingInfo: PairingWindowInfo?
    private var listener: NWListener?
    /// Relay owns the public port and forwards to this loopback port; nil when listening directly.
    private var innerPort: UInt16?
    private var relayMode = Relay.enabled
    private var relayStarted = false
    private(set) var listening = false
    private var rebuilding = false, rebuildAgain = false
    var lastEvent: String? { didSet { publish() } }
    private var storeObserver: AnyObject?
    private var advertiser: Advertising?
    private var grantWatch: DispatchSourceTimer?
    var onSnapshot: ((HostStatusSnapshot) -> Void)?
    private var lastSnapshot: HostStatusSnapshot?

    /// hostQueue copies of what the first-message check needs.
    private let flagLock = NSLock()
    private var _pairingOpen = false
    private var pairingOpenNow: Bool { flagLock.lock(); defer { flagLock.unlock() }; return _pairingOpen }
    /// hostQueue. Connections without a valid first message yet: at most `preAuthPerAddress` per client address and
    /// `preAuthTotal` in all. Past either, the oldest one (of that address, or of the address holding the most) is
    /// closed, so idle connections from one address can't lock out a pairing or a reconnect from another.
    private var pending: [ObjectIdentifier: PendingConn] = [:]
    static let preAuthPerAddress = 2, preAuthTotal = 16
    /// A connection must finish TLS this soon after it was accepted, and send its first message within 10 s.
    static let preAuthTLSDeadline: TimeInterval = 4, preAuthFirstMessageDeadline: TimeInterval = 10

    init() {
        provider = makeHostProvider()
        log("host: auth \(provider.kind)")
        updateFlags()
        #if REMOTE_DEV_TOOLS
        let lifetime = min(3600, max(1, Double(ProcessInfo.processInfo.environment["RHOST_PAIR_LIFETIME"] ?? "") ?? 300))
        #else
        let lifetime: TimeInterval = 300
        #endif
        pairing = provider.makePairingHost(lifetime: lifetime)
        pairing.port = opts.port
        pairing.onChange = { [weak self] info in DispatchQueue.main.async { self?.pairingChanged(info) } }
        pairing.onEvent = { [weak self] e in DispatchQueue.main.async { self?.lastEvent = e } }
        storeObserver = provider.observeChanges(queue: .main) { [weak self] in self?.pairsChanged() }
    }

    private func updateFlags() {
        flagLock.lock(); _pairingOpen = pairingInfo != nil && pairing?.isOpen == true; flagLock.unlock()
    }

    // MARK: listener

    func start() {
        makeListener { [self] ok in
            guard ok else { cannotListen(); return }
            innerUp = true
            if !relayMode { publicPortReady() }   // relay mode: once the relay has bound the public port (startRelay)
        }
        log("rhost listening on \(opts.port) synthetic=\(opts.synthetic)")
    }

    /// The inner listener is up (rebuilds apply to it); `listening` is about the public port.
    private var innerUp = false
    private var startedServices = false

    /// The public port accepts connections: say so in the snapshot, then advertise (once).
    private func publicPortReady() {
        listening = true
        publish()
        guard !startedServices else { return }
        startedServices = true
        startAdvertising()
        refreshTailnetAddresses()   // ready before the first pairing window, usually
        #if REMOTE_DEV_TOOLS   // a window without a click: dev runs only
        if ProcessInfo.processInfo.environment["RHOST_OPEN_PAIRING"] == "1" || opts.openPairing { _ = openPairing() }
        #endif
    }

    /// The public port can't be had (another app holds it). By hand (--foreground): exit 1. Under launchd, an exit
    /// would only be restarted every few seconds while the UI showed "Waiting for a connection"; stay up instead,
    /// with `listening` false in the snapshot (the UI says the port is in use), and try again every 30 s.
    private func cannotListen() {
        log("cannot listen on \(opts.port)")
        guard underLaunchd else { exit(1) }
        listening = false
        lastEvent = "Port \(opts.port) is in use by another app. Trying again every 30 s."
        publish()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [self] in
            log("listener: trying port \(opts.port) again")
            listener?.cancel(); listener = nil
            innerUp = false
            relayMode = Relay.enabled; relayStarted = false; innerPort = nil
            start()
        }
    }

    /// Builds the inner listener for the current pair set. Relay mode: on 127.0.0.1, on `innerPort` once known.
    /// With a timeout, a listener that isn't ready by then (stuck in .waiting) is cancelled and reported as failed.
    private func makeListener(timeout: TimeInterval? = nil, _ done: @escaping (Bool) -> Void) {
        pskFingerprint = currentFingerprint()
        let params = provider.listenerParameters(pairingOpen: pairingOpenNow)
        params.allowLocalEndpointReuse = true
        let l: NWListener
        do {
            if relayMode {
                let p = innerPort.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
                params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: p)
                l = try NWListener(using: params)
            } else {
                params.requiredLocalEndpoint = nil
                l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: opts.port)!)
            }
        } catch { log("listener: \(error)"); done(false); return }
        var reported = false
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self, weak l] st in
            log("listener: \(st)")
            DispatchQueue.main.async {
                guard let self, let l else { return }
                switch st {
                case .ready:
                    guard !reported else { return }
                    reported = true
                    self.listener = l
                    if self.relayMode && !self.relayStarted, let inner = l.port?.rawValue { self.startRelay(inner) }
                    done(true)
                case .failed:
                    l.cancel()
                    if !reported { reported = true; done(false) }
                    else if self.listener === l { self.listener = nil; self.rebuild("listener failed") }
                default: break
                }
            }
        }
        l.start(queue: hostQueue)
        if let timeout {
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak l] in
                guard !reported else { return }
                reported = true
                log("listener: not ready after \(String(format: "%.1f", timeout)) s")
                l?.cancel()
                done(false)
            }
        }
    }

    private func startRelay(_ inner: UInt16) {
        relayStarted = true
        innerPort = inner
        Relay.start(port: opts.port, inner: inner) { ok in
            DispatchQueue.main.async { [self] in
                if ok { log("relay: port \(opts.port) -> 127.0.0.1:\(inner)"); publicPortReady(); return }
                log("relay: falling back to the direct listener on \(opts.port)")
                relayMode = false
                innerPort = nil
                listener?.cancel(); listener = nil
                innerUp = false
                makeListener { [self] ok in
                    guard ok else { cannotListen(); return }
                    innerUp = true
                    publicPortReady()
                }
            }
        }
    }

    /// A new PSK set on the same port: cancel the listener, bind again for up to 2 s, else exit 75 so launchd
    /// restarts us (the displays come back). Relay keeps forwarding to the same inner port; live sessions stay.
    func rebuild(_ why: String) {
        guard innerUp else { return }
        if rebuilding { rebuildAgain = true; return }
        rebuilding = true
        updateFlags()
        listener?.cancel()
        listener = nil
        let deadline = Date().addingTimeInterval(2)
        func attempt() {
            makeListener(timeout: max(0.2, deadline.timeIntervalSinceNow)) { [self] ok in
                if ok {
                    log("listener rebuilt (\(why)) on \(listener?.port.map { "\($0.rawValue)" } ?? "?")")
                    rebuilding = false
                    if rebuildAgain { rebuildAgain = false; rebuild("coalesced") }
                    return
                }
                guard Date() < deadline else { log("listener rebuild failed for 2 s: exiting 75 for a restart"); exit(75) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { attempt() }
            }
        }
        attempt()
    }

    // MARK: admission (hostQueue)

    private func accept(_ c: NWConnection) {
        let p = PendingConn(c)
        makeRoom(for: p.host)
        pending[ObjectIdentifier(p)] = p
        p.onPreAuthClose = { [weak self] p in self?.pending[ObjectIdentifier(p)] = nil }
        p.firstMessage = { [weak self] p, t, d in
            self?.pending[ObjectIdentifier(p)] = nil
            self?.firstMessage(p, t, d)
        }
        let t = DispatchSource.makeTimerSource(queue: hostQueue)
        t.schedule(deadline: .now() + Self.preAuthTLSDeadline)
        t.setEventHandler { [weak p, weak t] in
            guard let p else { return }
            if !p.tlsReady {
                p.msg.close("TLS not finished within \(Int(Self.preAuthTLSDeadline)) s")
            } else if Date().timeIntervalSince(p.since) >= Self.preAuthFirstMessageDeadline - 0.05 {
                p.msg.close("no valid first message within \(Int(Self.preAuthFirstMessageDeadline)) s")
            } else {
                t?.schedule(deadline: .now() + Self.preAuthFirstMessageDeadline - Date().timeIntervalSince(p.since))
            }
        }
        t.resume()
        p.timer = t
        p.msg.start { [weak p] in
            guard let p else { return }
            p.tlsReady = true
            log("client connected: \(p.address)")
        }
    }

    /// hostQueue. Before a new pending connection from `host`: close the oldest one past the per-address limit, then
    /// past the total (from the address that holds the most; ties go to the oldest connection).
    private func makeRoom(for host: String) {
        let same = pending.values.filter { $0.host == host }
        if same.count >= Self.preAuthPerAddress, let old = same.min(by: { $0.since < $1.since }) {
            evict(old, "\(same.count) connections from \(host) already waiting")
        }
        guard pending.count >= Self.preAuthTotal else { return }
        let byHost = Dictionary(grouping: pending.values, by: \.host)
        let victim = byHost.values.max { a, b in
            a.count != b.count ? a.count < b.count : a.map(\.since).min()! > b.map(\.since).min()!
        }?.min { $0.since < $1.since }
        if let victim { evict(victim, "\(pending.count) connections already waiting") }
    }

    private func evict(_ p: PendingConn, _ why: String) {
        pending[ObjectIdentifier(p)] = nil
        log("pre-auth: \(why); closing the oldest, \(p.address)")
        p.msg.close("pre-auth limit")
    }

    private func firstMessage(_ p: PendingConn, _ t: MsgType, _ d: Data) {
        let decision = provider.decide(type: t, payload: d, conn: p.msg.conn, pairingOpen: pairingOpenNow)
        var isPairing = false, isReject = false
        if case .pairing = decision { isPairing = true }
        if case .reject = decision { isReject = true }
        // The authenticator already checked the suite for pairing and hellos (and says why in its reject); this
        // second check covers the rest (unpair) and must not turn a reject with a reason into a bare close.
        guard isReject || provider.suiteAllowed(p.msg.conn, pairing: isPairing) else {
            log("rejecting \(p.address): cipher suite not allowed"); p.msg.close("cipher suite not allowed"); return
        }
        switch decision {
        case .pairing:
            log("pairing connection from \(p.address)")
            pairing.handle(p.msg, firstPayload: d, peerAddress: p.host, queue: hostQueue)
        case .unpair(let id):
            let name = provider.store.record(id)?.peerName ?? id
            log("unpair from \(name) (\(p.address))")
            try? provider.store.remove(id)
            p.msg.send(.unpairAck, Data())
            hostQueue.asyncAfter(deadline: .now() + 1) { p.msg.close("unpaired") }
            DispatchQueue.main.async { self.lastEvent = "Unpaired by \(name)"; self.pairsChanged() }
        case .reject(let r):
            reject(p, r)
        case .session(let rec):
            guard t == .hello, let h = try? JSONDecoder().decode(Hello.self, from: d) else { p.msg.close("bad hello"); return }
            // Authenticated: lift the 64 KB pre-auth frame limit (hostQueue, before the next header is read).
            p.msg.authenticated = true
            DispatchQueue.main.async { self.admit(p, h, rec) }
        }
    }

    /// hostQueue. helloReject, then close once it was handed to the network (MsgConn.reject keeps the MsgConn
    /// alive until then); the client reports it as CloseReason.rejected.
    private func reject(_ p: PendingConn, _ r: HelloRejectReason) {
        log("rejecting \(p.address): \(r.rawValue)")
        p.msg.reject(r)
    }

    /// Main. Only an authenticated hello touches `current`: the same peer replaces its own session (reconnects),
    /// and a different peer gets busy.
    private func admit(_ p: PendingConn, _ h: Hello, _ r: PairRecord) {
        // The decision was made on hostQueue; a revoke (unpair, "can control" off) may have landed since, and
        // enforce() has already run for it. Check again here, where `current` changes.
        guard let rec = provider.store.record(r.peerDeviceID), rec.peerMayControlMe, let admittedKey = keyHash(r.peerDeviceID) else {
            log("rejecting \(p.address): \(r.peerName) was revoked during admission")
            hostQueue.async { self.reject(p, .notAllowed) }
            return
        }
        if let cur = current, !cur.ended {
            if cur.peerID != rec.peerDeviceID {
                lastEvent = "\(rec.peerName) tried to connect while \(cur.peerName) is connected"
                hostQueue.async { self.reject(p, .busy) }
                return
            }
            cur.conn.closeGracefully("replaced by the same peer")
            cur.teardown()
        }
        let suite = PairTLS.negotiatedSuite(p.msg.conn).map { String(format: "0x%04X", $0) } ?? "?"
        log("admitted paired peer \(rec.peerName) from \(p.address), TLS suite \(suite)")
        // The client's kind (its icon here): existing pairs learn it on their next session.
        if provider.store.notePeerKind(rec.peerDeviceID, h.clientKind) { log("stored the kind of \(rec.peerName): \(h.clientKind!.rawValue)") }
        current = Session(p, hello: h, record: rec, name: rec.peerName)
        current?.keyHash = admittedKey
        publish()
    }

    /// Closes the live session if its peer is no longer allowed: unpaired, or "can control" off.
    private func enforce() {
        guard let s = current, !s.ended else { return }
        let why: String?
        if provider.store.record(s.peerID)?.peerMayControlMe != true { why = "access revoked" }
        else if keyHash(s.peerID) != s.keyHash { why = "the pairing was replaced" }   // its key changed under it
        else { why = nil }
        guard let why else { return }
        log("closing the session of \(s.peerName): \(why)")
        lastEvent = "Ended the session of \(s.peerName): \(why)"
        s.conn.closeGracefully(why)
        s.teardown()
    }

    /// The pair IDs and key hashes the listener's PSK set was built from: a change notification whose store didn't
    /// change that (a permission toggle, a lastConnected update, another process's post) doesn't rebuild.
    private var pskFingerprint = ""
    private func currentFingerprint() -> String {
        provider.store.records().map { r in r.peerDeviceID + "=" + (keyHash(r.peerDeviceID) ?? "-") }.sorted().joined(separator: ",")
    }

    /// SHA-256 of a peer's pair key (hex), nil without a key.
    private func keyHash(_ id: String) -> String? {
        (try? provider.store.key(id)).map { key in
            key.withUnsafeBytes { SHA256.hash(data: Data($0)) }.map { String(format: "%02x", $0) }.joined()
        }
    }

    private func pairsChanged() {
        let fp = currentFingerprint()
        if fp != pskFingerprint { rebuild("pairs changed") }
        enforce()
        publish()
    }

    // MARK: pairing window

    func openPairing() -> PairingWindowInfo {
        refreshTailnetAddresses()
        let info = pairing.open()
        pairingInfo = info
        log("pairing window open until \(info.expires)")
        #if REMOTE_DEV_TOOLS
        if ProcessInfo.processInfo.environment["RHOST_DEV_PAIRCODE"] == "1" && opts.foreground { log("pairing code: \(info.code)") }
        #endif
        rebuild("pairing window opened")
        updateAdvertising()
        publish()
        return info
    }

    /// The tailnet name and IPs for P6, from the Tailscale CLI (up to 3 s, off the main queue). PairingHost reads
    /// them on hostQueue when a P1 arrives, so they are set there; a P1 in the first moments may go without them.
    private let tailscale = TailscaleCLI()
    private func refreshTailnetAddresses() {
        guard tailscale.available else { return }
        let port = opts.port
        Task { [weak self] in
            guard let self else { return }
            let addrs = await self.tailscale.selfAddresses(port: port)
            hostQueue.async { self.pairing.extraAddresses = addrs }
        }
    }

    func closePairing() {
        guard pairingInfo != nil else { return }
        pairing.close()
        pairingChanged(nil)
    }

    private func pairingChanged(_ info: PairingWindowInfo?) {
        let wasOpen = pairingOpenNow
        if let info { pairingInfo = info } else if var i = pairingInfo { i.state = .closed; pairingInfo = i }
        if let i = pairingInfo {
            switch i.state {
            case .wrongCode: lastEvent = "A wrong code was entered from \(i.peerAddress ?? "an unknown address")"
            case .paired: lastEvent = "Paired with \(i.peerName ?? "a new Mac")"
            default: break
            }
        }
        updateFlags()
        if pairingOpenNow != wasOpen { rebuild(pairingOpenNow ? "pairing window opened" : "pairing window closed"); updateAdvertising() }
        publish()
    }

    // MARK: permissions

    /// Asks for a permission (the system prompt, once). After a Screen Recording grant we restart (exit 75), because
    /// capture only works in a process started with the grant.
    func requestPermission(_ p: HostPermission) -> Bool {
        switch p {
        case .accessibility:
            return InputInjector.checkTrusted(prompt: true)
        case .screenRecording:
            if CGPreflightScreenCaptureAccess() { return true }
            let ok = CGRequestScreenCaptureAccess()
            if !ok { watchScreenRecordingGrant() }
            return ok
        }
    }

    func requestMissingPermissions() {
        guard !opts.synthetic else { return }
        if !CGPreflightScreenCaptureAccess() { _ = requestPermission(.screenRecording) }
        if !AXIsProcessTrusted() { _ = requestPermission(.accessibility) }
    }

    private func watchScreenRecordingGrant() {
        guard grantWatch == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        let until = Date().addingTimeInterval(600)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in
            if CGPreflightScreenCaptureAccess() {
                self?.publish()
                if underLaunchd && current == nil { log("screen recording granted: exiting 75 so launchd restarts us with it"); exit(75) }
            }
            if Date() > until { self?.grantWatch?.cancel(); self?.grantWatch = nil }
        }
        t.resume()
        grantWatch = t
    }

    // MARK: Bonjour

    private var txt: DiscoveryTXT {
        let me = provider.me
        return DiscoveryTXT(deviceID: me.deviceID, name: me.name, localHostName: me.localHostName, model: me.model,
                            accepting: opts.synthetic || CGPreflightScreenCaptureAccess(), pairing: pairingOpenNow,
                            protocolVersion: protocolVersion, kind: me.kind)
    }

    private func startAdvertising() {
        guard ProcessInfo.processInfo.environment["RHOST_BONJOUR"] != "0" else { return }
        advertiser = provider.makeAdvertiser(port: opts.port, txt: txt)
        advertiser?.start()
    }

    private func updateAdvertising() { advertiser?.update(txt) }

    // MARK: status

    func snapshot() -> HostStatusSnapshot {
        HostStatusSnapshot(listening: listening, port: opts.port, screenRecording: CGPreflightScreenCaptureAccess(),
                           accessibility: AXIsProcessTrusted(), virtualDisplays: DisplayPool.displays.count,
                           session: current.flatMap { $0.ended ? nil : $0.info }, pairing: pairingInfo,
                           lastEvent: lastEvent, helperBuild: HelperProcess.build(of: Bundle.main))
    }

    /// Pushes the snapshot to the UI if it changed. Called on events, and every 2 s for RTT and permission changes.
    func publish() {
        let s = snapshot()
        guard s != lastSnapshot else { return }
        if let l = lastSnapshot, l.screenRecording != s.screenRecording { updateAdvertising() }   // TXT h
        lastSnapshot = s
        onSnapshot?(s)
    }

    func disconnectSession() {
        guard let s = current else { return }
        log("disconnect requested by the UI")
        s.conn.closeGracefully("disconnected on the host")
        s.teardown()
    }

    func bringWindowsHere() {
        let n = WindowGather.gather(into: WindowGather.sessionDisplays)
        log("bring windows here (UI): moved \(n)")
    }
}
