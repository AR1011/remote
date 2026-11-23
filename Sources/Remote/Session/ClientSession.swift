import AppKit
import Network
import Shared
import Pairing
import Discovery
import HostServiceAPI
import RemoteUI

// The client session (`Remote --host …`, spawned by the launcher): runs on the Mac you sit at. It exits with a
// SessionExit code (HostServiceAPI) and logs "disconnected: <why>" for the launcher.
//   --host H            host address (required)
//   --port N
//   --pair ID           the host's device ID (required): the key comes from the pair store. Without it the session
//                       refuses to start (exit 2): the host Mac must be paired first
//   --path KIND         lan|tailnetDirect|tailnetRelayed|tailnetUnknown|manual, from the launcher: picks the default
//                       bitrate when --bitrate isn't given, and is reported to the host as pathInfo.relayed
//   --displays N        how many remote displays (default: one per local screen). 1 = "half mode"
//   --size WxH@S        override virtual display size in points and scale (e.g. 1920x1080@2)
//   --codec hevc|h264   (default hevc)
//   --bitrate MBPS      per display (default by path: LAN 60, tailnet direct 30, relayed/unknown non-LAN 10 at 60 Hz)
//   --fullscreen        borderless window covering local screen(s); --screens 1,0 picks which local screens
//   --capture           grab all keys with an event tap (needs Accessibility); Ctrl+Opt+Cmd+Esc toggles
//   --headless          no windows: decode only and print stats (for testing)
//   --dump DIR          write a PNG of each display's frame at --dump-at frame numbers (default 120)
//   --duration S        exit after S seconds
//   --local-cursor      keep local cursor visible over the stream
//   --name NAME         Mac name shown on the lock screen and window titles
//   --stats             start with the stats overlay on (Ctrl+Opt+Shift+S toggles it)
//   --presenter metal|avsb  how decoded tiles reach the screen (default metal; env RCLIENT_PRESENTER)
//   --present-sync 0|1  metal: CAMetalLayer.displaySyncEnabled (default 0; env RCLIENT_PRESENT_SYNC)
//   --drawables N       metal: CAMetalLayer.maximumDrawableCount, 2 or 3 (default 3; env RCLIENT_DRAWABLES)
//   --metal-cs none     metal: no layer colorspace (no colour matching; default srgb)
//   --no-clipboard      no clipboard sync this session (the launcher passes it when "Share clipboard" is off)

struct ClientOptions {
    var host = ""
    var port: UInt16 = defaultPort
    var displays: Int?
    var size: DisplayRequest?
    var codec = "hevc"
    var bitrate = 60
    var bitrateSet = false
    var pair: String?
    var path: PathKind?
    var fullscreen = false
    var screens: [Int]?
    var capture = false
    var headless = false
    var dumpDir: String?
    var dumpAt = 120
    var duration: Double?
    var localCursor = true
    var inputTest = false
    var cursorTest = false
    var probes = 0
    var hz: Int?
    var name: String?
    var statsOverlay = false
    var presenter = ProcessInfo.processInfo.environment["RCLIENT_PRESENTER"] ?? "metal"
    // vsync off: decode -> on screen ~4 ms instead of 12-15 ms (docs/ARCHITECTURE.md, "Metal presenter").
    var presentSync = ProcessInfo.processInfo.environment["RCLIENT_PRESENT_SYNC"] == "1"
    var drawables = Int(ProcessInfo.processInfo.environment["RCLIENT_DRAWABLES"] ?? "") ?? 3
    var metalColorspace = "srgb"
    var clipboard = true
}

func parseClientArgs() -> ClientOptions {
    var o = ClientOptions()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--host": o.host = it.next() ?? o.host
        case "--port": o.port = UInt16(it.next() ?? "") ?? o.port
        case "--displays": o.displays = Int(it.next() ?? "")
        case "--size":
            let p = (it.next() ?? "").split(whereSeparator: { $0 == "x" || $0 == "@" }).compactMap { Int($0) }
            if p.count >= 2 { o.size = DisplayRequest(width: p[0], height: p[1], scale: p.count > 2 ? p[2] : 1, refresh: 60) }
        case "--codec": o.codec = it.next() ?? o.codec
        case "--bitrate": if let b = Int(it.next() ?? "") { o.bitrate = b; o.bitrateSet = true }
        case "--pair": o.pair = it.next()
        case "--path": o.path = PathKind(rawValue: it.next() ?? "")
        case "--fullscreen": o.fullscreen = true
        case "--screens": o.screens = (it.next() ?? "").split(separator: ",").compactMap { Int($0) }
        case "--capture": o.capture = true
        case "--headless": o.headless = true
        case "--dump": o.dumpDir = it.next()
        case "--dump-at": o.dumpAt = Int(it.next() ?? "") ?? o.dumpAt
        case "--duration": o.duration = Double(it.next() ?? "")
        case "--remote-cursor": o.localCursor = false   // cursor drawn into the video instead (lags)
        case "--input-test": o.inputTest = true
        case "--cursor-test": o.cursorTest = true
        case "--hz": o.hz = Int(it.next() ?? "")
        case "--probe": o.probes = Int(it.next() ?? "") ?? 50
        case "--name": o.name = it.next()
        case "--stats": o.statsOverlay = true
        case "--presenter": o.presenter = it.next() ?? o.presenter
        case "--present-sync": o.presentSync = (it.next() ?? "0") != "0"
        case "--drawables": o.drawables = Int(it.next() ?? "") ?? o.drawables
        case "--metal-cs": o.metalColorspace = it.next() ?? o.metalColorspace
        case "--no-clipboard": o.clipboard = false
        default: log("unknown arg \(a)")
        }
    }
    return o
}

/// Rolling latency stats for one display.
final class Stats {
    var frames = 0, bytes = 0
    var enc: [Double] = [], net: [Double] = [], dec: [Double] = [], total: [Double] = []
    /// metal presenter only: decode done -> on the glass, and capture -> on the glass.
    var pres: [Double] = [], glass: [Double] = []
    func add(_ a: inout [Double], _ v: Double) { a.append(v) }
    func summary(_ a: [Double]) -> String {
        guard !a.isEmpty else { return "-" }
        let s = a.sorted()
        return String(format: "%.1f/%.1f", s[s.count / 2], s[min(s.count - 1, s.count * 95 / 100)])
    }
}

final class Client: NSObject, NSApplicationDelegate {
    var conn: MsgConn!
    var decoders: [[Decoder]] = []   // [display][tile]
    var views: [StreamView] = []
    var windows: [NSWindow] = []
    var stats: [Stats] = []
    let statsLock = NSLock()
    var clockOffset: Int64 = 0       // host - client
    var bestRtt: UInt64 = .max
    var connected = false
    var keyCapture: KeyCapture?
    var requests: [DisplayRequest] = []
    var ack0Count = 1
    var localScreens: [NSScreen] = []
    var dumped = Set<Int>()
    var probe: Probe?
    var remoteCursor: NSCursor?
    /// Per display; copts.bitrate, or the path's default when --bitrate wasn't given.
    var bitrate = copts.bitrate
    var hzCap: Int?
    var auth: ClientAuth!
    /// netQueue. Set by a helloReject or by MsgConn's typed close reason, before onClose.
    var exitCode: SessionExit?
    var closeReason: CloseReason?
    let rtts = RttWindow()
    /// The remote address actually dialled (after DNS), for pathInfo.wan.
    var wan = false
    var pathTimer: DispatchSourceTimer?
    var hostName: String { copts.name ?? copts.host }
    /// Clipboard sync (nil with --no-clipboard). Runs once the helloAck agreed to it; until then it ignores
    /// clipboard messages.
    var clipboard: ClipboardSync?
    /// Main. Input held back after a Cmd-V until the clipboard it pastes has gone out (holdPaste).
    var heldInput: [InputEvent]?
    var holdGen = 0

    func makeCursor(_ d: Data) -> NSCursor? {
        var r = ByteReader(d)
        guard let hx = r.f32(), let hy = r.f32(), let w = r.f32(), let h = r.f32() else { return nil }
        let png = r.rest()
        guard let img = NSImage(data: png) else { return nil }
        img.size = NSSize(width: CGFloat(w), height: CGFloat(h))
        log("cursor: \(Int(w))x\(Int(h))pt hot (\(hx),\(hy)) \(png.count)B")
        if let dir = copts.dumpDir { try? png.write(to: URL(fileURLWithPath: "\(dir)/cursor-\(png.count).png")) }
        return NSCursor(image: img, hotSpot: NSPoint(x: CGFloat(hx), y: CGFloat(hy)))
    }

    /// Held for the whole session: App Nap would coalesce the 500 ms ping timer of an occluded or background
    /// session past the host's 15 s idle limit, and the host would end it.
    private var napActivity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ n: Notification) {
        guard !copts.host.isEmpty else { log("no host: pass --host <address>"); exit(2) }
        guard let pair = copts.pair else {
            log("disconnected: \(hostName) must be paired first. Pair it in Remote, then pass --pair <host device ID>.")
            exit(2)
        }
        napActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                            reason: "Remote session (pings and acks to the host)")
        switch makeClientAuth(pair: pair) {
        case .success(let a): auth = a
        case .failure(let f): log("disconnected: \(f.code.message(name: hostName) ?? "\(f.code)")"); exit(f.code.rawValue)
        }
        if !copts.bitrateSet {
            (bitrate, hzCap) = PathClass.defaults(path: copts.path, host: copts.host)
            if bitrate != copts.bitrate || hzCap != nil {
                log("path \(copts.path?.rawValue ?? "unknown"): default bitrate \(bitrate) Mbps" + (hzCap.map { ", up to \($0) Hz" } ?? ""))
            }
        }
        buildRequests()
        if copts.clipboard {
            clipboard = ClipboardSync(side: "client", send: { [weak self] d in self?.conn.send(.clipboard, d) }, writeQueue: .main)
        }
        netQueue.sync { dial() }
        // Don't sit forever on a wrong address: the launcher is waiting to show what went wrong. This also bounds
        // the TLS handshake (connected is set once TLS is up).
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, !self.connected else { return }
            log("disconnected: could not reach \(copts.host) within 15s")
            exit(SessionExit.unreachable.rawValue)
        }
        if let d = copts.duration {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { self.printStats(); log("duration reached"); self.quit() }
        }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.printStats() }
        NotificationCenter.default.addObserver(forName: .toggleStats, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.statsOverlay.toggle()
            log("stats overlay \(self.statsOverlay ? "on" : "off")")
            self.views.forEach { $0.overlay.showStats = self.statsOverlay }
        }
        RunLoop.main.add(t, forMode: .common)
    }

    /// Dials made so far beyond the first; only before TLS is up, and only for a listener rebuild on the host.
    var redials = 0

    /// netQueue. One connection attempt. A failure that a listener rebuild on the host causes (PairTLS.isRebuildRace:
    /// the old listener's backlog, or the port between two listeners) is retried up to twice before TLS is up.
    func dial() {
        closeReason = nil
        let c = NWConnection(host: NWEndpoint.Host(copts.host), port: NWEndpoint.Port(rawValue: copts.port)!,
                             using: auth.parameters())
        let mc = MsgConn(c, queue: netQueue)
        // Off the LAN, back off 1, 2, 4, 8 s while the path is waiting.
        mc.backoffWhileWaiting = PathClass.isWAN(copts.host)
        conn = mc
        conn.onMessage = { [weak self] t, d in self?.onMessage(t, d) }
        conn.onCloseReason = { [weak self, weak mc] r in if let self, mc === self.conn { self.closeReason = r } }
        conn.onClose = { [weak self, weak mc] why in
            guard let self, mc === self.conn else { return }
            if !self.connected, self.redials < 2, let r = self.closeReason, PairTLS.isRebuildRace(r) {
                self.redials += 1
                log("connection failed while the host rebuilt its listener (\(why)); dialling again")
                netQueue.asyncAfter(deadline: .now() + 0.15) { self.dial() }
                return
            }
            let code = self.exitStatus(why)
            // The launcher shows the last "disconnected:" line; give it the sentence for the auth failures.
            switch SessionExit(rawValue: code) {
            case let e? where [.unpaired, .badKey, .notAllowed, .busy, .version, .forwardSecrecy].contains(e):
                log("disconnected: \(e.message(name: self.hostName)!) (\(why))")
            default: log("disconnected: \(why)")
            }
            DispatchQueue.main.async {
                self.connected = false
                self.keyCapture?.uninstall()
                NSApp.presentationOptions = []
                exit(code)
            }
        }
        conn.start { [weak self] in
            guard let self else { return }
            log("connected to \(copts.host):\(copts.port) (paired)")
            self.connected = true
            var h = Hello(version: protocolVersion, displays: self.requests, codec: copts.codec,
                          bitrateMbps: self.bitrate, localCursor: copts.localCursor, clipboard: copts.clipboard)
            guard self.auth.fill(&h, conn: self.conn.conn) else {
                self.exitCode = .badKey
                self.conn.close("could not compute the hello proof")
                return
            }
            self.conn.sendJSON(.hello, h)
            self.wan = Self.dialledWAN(self.conn.conn)
            self.startPings()
        }
    }

    func quit() {
        if connected { var e = InputEvent(kind: .releaseAll); e.display = 0; conn.send(.input, e.encode()) }
        keyCapture?.uninstall()
        NSApp.presentationOptions = []
        netQueue.asyncAfter(deadline: .now() + 0.1) { exit(0) }
    }

    /// netQueue. The exit status for a closed connection. 0 when the host ended the session (eof), 1 for other
    /// failures after the session started; the auth failures get their SessionExit code.
    func exitStatus(_ why: String) -> Int32 { exitReason()?.rawValue ?? (why == "eof" ? 0 : 1) }

    func exitReason() -> SessionExit? {
        if let e = exitCode { return e }
        switch closeReason {
        case .rejected(let r)?: return SessionExit(r)
        case .tls(let e)?:
            switch PairTLS.classify(e) {
            case .unpaired?: return .unpaired
            case .badKey?: return .badKey
            case nil: return .unreachable
            }
        case .network?: if !connected { return .unreachable }
        default: break
        }
        return nil
    }

    /// Whether the address we reached is a tailnet or public one (pathInfo.wan; the host's unackedLimit).
    static func dialledWAN(_ c: NWConnection) -> Bool {
        if case .hostPort(let h, _)? = c.currentPath?.remoteEndpoint {
            switch h {
            case .ipv4(let a): return PathClass.isWAN("\(a)")
            case .ipv6(let a): return PathClass.isWAN("\(a)")
            case .name(let n, _): return PathClass.isWAN(n)
            @unknown default: break
            }
        }
        return PathClass.isWAN(copts.host)
    }

    /// netQueue, every 2 s: the min RTT over 10 s and the path kind, for the host's flow control; and a log line
    /// for the launcher's path badge (every time on a WAN path, once on a LAN).
    func sendPathInfo() {
        guard let rtt = rtts.minMs else { return }
        let p = PathInfo(rttMs: rtt, relayed: copts.path == .tailnetRelayed, wan: wan)
        conn.sendJSON(.pathInfo, p)
        clipboard?.setRate(sessionMbps: bitrate * max(1, requests.count), wanOrRelayed: p.wan || p.relayed)
        statsLock.lock(); streamPath = StreamPath(p); statsLock.unlock()
        if wan || !pathLogged { pathLogged = true; log(SessionPathReport.line(p)) }
    }
    /// The stats overlay's path row, from the last pathInfo (statsLock).
    var streamPath: StreamPath?
    var pathLogged = false

    func buildRequests() {
        let all = NSScreen.screens
        if let s = copts.screens { localScreens = s.compactMap { $0 < all.count ? all[$0] : nil } } else { localScreens = all }
        let n = copts.displays ?? localScreens.count
        if localScreens.count > n { localScreens = Array(localScreens.prefix(n)) }
        for i in 0..<n {
            let scr = i < localScreens.count ? localScreens[i] : all[0]
            // Match the local panel's refresh (capped at 120) unless --hz overrides.
            let hz = copts.hz ?? min(hzCap ?? 120, max(30, scr.maximumFramesPerSecond))
            if var s = copts.size { s.refresh = hz; requests.append(s); continue }
            let f = scr.frame
            requests.append(DisplayRequest(width: Int(f.width), height: Int(f.height), scale: Int(scr.backingScaleFactor),
                                           refresh: hz))
        }
        for (i, s) in all.enumerated() {
            log("local screen \(i): \(Int(s.frame.width))x\(Int(s.frame.height))pt @\(s.backingScaleFactor)x \(s.maximumFramesPerSecond)Hz")
        }
        log("requesting: " + requests.map { "\($0.width)x\($0.height)@\($0.scale) \($0.refresh)Hz" }.joined(separator: ", "))
    }

    func startPings() {
        let t = DispatchSource.makeTimerSource(queue: netQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(500))
        t.setEventHandler { [weak self] in
            var w = ByteWriter(); w.u64(nowNs()); self?.conn.send(.ping, w.data)
        }
        t.resume()
        pingTimer = t
        let pt = DispatchSource.makeTimerSource(queue: netQueue)
        pt.schedule(deadline: .now() + 2, repeating: 2)
        pt.setEventHandler { [weak self] in self?.sendPathInfo() }
        pt.resume()
        pathTimer = pt
    }
    var pingTimer: DispatchSourceTimer?
    /// netQueue.
    var ignoredClipboard = false
    var remoteLocked = false
    var typedWhileLocked = 0
    var lockPhase = LockPhase.typing
    var statsOverlay = copts.statsOverlay

    /// Time spent handling messages on the receive queue since the last stats line (decode runs here unless async).
    var netBusyNs: UInt64 = 0

    func onMessage(_ t: MsgType, _ d: Data) {
        let recv = nowNs()
        defer { let b = nowNs() &- recv; statsLock.lock(); netBusyNs &+= b; statsLock.unlock() }
        switch t {
        case .helloAck:
            guard let ack = try? JSONDecoder().decode(HelloAck.self, from: d) else { return }
            log("host ack: source=\(ack.source) " + ack.displays.map { "\($0.pixelWidth)x\($0.pixelHeight)" }.joined(separator: ", "))
            ack0Count = ack.displays.count
            setupDisplays(ack)   // decoders on netQueue; windows hop to main
            if let c = clipboard {
                if ack.clipboard == true {
                    c.setRate(sessionMbps: bitrate * max(1, requests.count), wanOrRelayed: wan || copts.path == .tailnetRelayed)
                    c.start()
                } else {
                    log("clipboard: off for this session (the host doesn't share its clipboard)")
                }
            }
            // The host's kind (its icon here): existing pairs learn it on their next session. Off netQueue (a file write).
            if let k = ack.hostKind {
                let id = auth.hostID
                DispatchQueue.global(qos: .utility).async {
                    if PairStores.shared().notePeerKind(id, k) { log("stored the host's kind: \(k.rawValue)") }
                }
            }
        case .video:
            var ack = ByteWriter(); ack.u32(UInt32(d.count)); conn.send(.frameAck, ack.data)
            guard d.count >= 3 else { return }
            let i = Int(d[d.startIndex]), t = Int(d[d.startIndex + 2])
            guard i < decoders.count, t < decoders[i].count else { return }
            statsLock.lock(); stats[i].bytes += d.count; statsLock.unlock()
            decoders[i][t].handle(d, recvNs: recv)
        case .status:
            guard let s = try? JSONDecoder().decode(HostStatus.self, from: d) else { return }
            log("host status: locked=\(s.locked)")
            // RCLIENT_PREVIEW_LOCK=typing|checking|failed draws the lock screen without locking the host (UI work).
            if let p = ProcessInfo.processInfo.environment["RCLIENT_PREVIEW_LOCK"] {
                DispatchQueue.main.async {
                    self.remoteLocked = true; self.typedWhileLocked = p == "typing" ? 9 : 0
                    self.lockPhase = p == "failed" ? .failed : p == "checking" ? .checking : .typing
                    self.updateLockOverlay()
                }
                return
            }
            DispatchQueue.main.async {
                self.remoteLocked = s.locked
                self.typedWhileLocked = 0
                self.lockPhase = .typing
                self.updateLockOverlay()
            }
        case .helloReject:
            let r = (try? JSONDecoder().decode([String: String].self, from: d))?["reason"].flatMap(HelloRejectReason.init)
            exitCode = r.map(SessionExit.init) ?? .notAllowed
            conn.close("rejected by the host: \(r?.rawValue ?? "unknown reason")")
        case .clipboard:
            if let c = clipboard { c.receive(d) } else if !ignoredClipboard {
                ignoredClipboard = true
                log("clipboard: ignored a clipboard message (--no-clipboard)")
            }
        case .cursor:
            guard let c = makeCursor(d) else { return }
            DispatchQueue.main.async {
                self.remoteCursor = c
                self.views.forEach { $0.setRemoteCursor(c) }
            }
        case .pong:
            var r = ByteReader(d)
            guard let t0 = r.u64(), let hostNs = r.u64() else { return }
            let rtt = recv - t0
            rtts.add(rtt, at: recv)
            // Keep the offset from the lowest-RTT sample (decays slowly so drift is tracked).
            if rtt <= bestRtt {
                bestRtt = rtt
                clockOffset = Int64(hostNs) - Int64(t0 + rtt / 2)
            } else {
                bestRtt += 50_000
            }
        default: break
        }
    }

    /// Holds the view for a display; set on main after the window exists.
    final class Sink { weak var view: StreamView? }

    func setupDisplays(_ ack: HelloAck) {
        var sinks: [Sink] = []
        statsLock.lock(); stats = ack.displays.map { _ in Stats() }; statsLock.unlock()
        for info in ack.displays {
            let i = info.index
            let tiles = info.tiles
            let sink = Sink()
            sinks.append(sink)
            let asm = TileAssembler()
            var decs: [Decoder] = []
            for t in tiles.indices {
            let dec = Decoder(index: i, tile: t, codec: ack.codec)
            dec.needKeyframe = { [weak self] in self?.requestKeyframe(i, tile: t) }
            decs.append(dec)
            dec.onImage = { [weak self] pb, hdr, recv in
                guard let self else { return }
                let done = nowNs()
                let off = self.clockOffset
                let capC = Double(Int64(hdr.captureNs) - off), encC = Double(Int64(hdr.encodedNs) - off)
                self.statsLock.lock()
                let s = self.stats[i]
                s.enc.append(Double(Int64(bitPattern: hdr.encodedNs &- hdr.captureNs)) / 1e6)
                s.net.append((Double(recv) - encC) / 1e6)
                s.dec.append(Double(Int64(bitPattern: done &- recv)) / 1e6)
                s.total.append((Double(done) - capC) / 1e6)
                self.statsLock.unlock()
                let ready = asm.add(tile: t, pb, hdr)
                guard !ready.isEmpty else { return }
                self.statsLock.lock(); s.frames += 1; self.statsLock.unlock()
                var probeSent: UInt64 = 0
                if i == 0, let p = self.probe {
                    for (tt, tpb, _) in ready {
                        let sent = p.onFrame(tpb, origin: tiles[tt].origin, scale: self.requests[0].scale)
                        if sent > 0 { probeSent = sent }
                    }
                }
                sink.view?.show(ready.map { ($0.0, $0.1) }, decodedNs: done, capturedNs: UInt64(max(0, Int64(capC))), probeSentNs: probeSent)
                for (tt, tpb, th) in ready {
                    let key = i * 256 + tt
                    if let dir = copts.dumpDir, !self.dumped.contains(key), th.group >= UInt32(copts.dumpAt) {
                        self.dumped.insert(key)
                        let path = "\(dir)/display\(i)-tile\(tt)-group\(th.group).png"
                        log("dump \(path): \(writePNG(tpb, to: path))")
                    }
                }
            }
            }
            decoders.append(decs)
        }
        DispatchQueue.main.async {
            if !copts.headless {
                for (k, info) in ack.displays.enumerated() {
                    let v = self.makeWindow(info.index, info)
                    self.views.append(v)
                    sinks[k].view = v
                }
                NSApp.activate(ignoringOtherApps: true)
            }
            if copts.capture { self.startCapture() }
            if copts.inputTest { self.runInputTest() }
            if copts.cursorTest, let r = self.requests.first {
                func move(_ p: CGPoint) -> InputEvent {
                    var e = InputEvent(kind: .mouseMove); e.x = Float(p.x / CGFloat(r.width)); e.y = Float(p.y / CGFloat(r.height)); return e
                }
                let te = ProbeGeometry.textEdit
                let inText = CGPoint(x: te.midX, y: te.midY)
                let seq: [(Double, CGPoint)] = [(3.0, ProbeGeometry.click), (4.0, inText), (5.0, ProbeGeometry.click), (6.0, inText)]
                for (t, p) in seq { DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.sendInput(move(p)) } }
                // Click into TextEdit (rhost --test-textedit) so a real app is active.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    var d = move(inText); d.kind = .mouseButton; d.down = true; self.sendInput(d)
                    d.down = false; self.sendInput(d)
                }
            }
            if copts.probes > 0, let r = self.requests.first {
                let p = Probe(count: copts.probes, display: r) { [weak self] e in self?.sendInput(e) }
                self.probe = p
                p.start()
            }
        }
    }

    /// Scripted input on remote display 0: move, click, drag, scroll, type "hi", Cmd+S.
    func runInputTest() {
        var steps: [(Double, InputEvent)] = []
        func at(_ t: Double, _ e: InputEvent) { steps.append((t, e)) }
        func mouse(_ k: InputKind, _ x: Float, _ y: Float, down: Bool = false, button: UInt8 = 0) -> InputEvent {
            var e = InputEvent(kind: k); e.x = x; e.y = y; e.down = down; e.button = button; return e
        }
        func key(_ c: UInt16, _ down: Bool, _ flags: UInt64 = 0) -> InputEvent {
            var e = InputEvent(kind: .key); e.keyCode = c; e.down = down; e.modifierFlags = flags; return e
        }
        at(1.0, mouse(.mouseMove, 0.5, 0.5))
        at(1.2, mouse(.mouseButton, 0.5, 0.5, down: true))
        at(1.3, mouse(.mouseButton, 0.5, 0.5, down: false))
        at(1.5, mouse(.mouseButton, 0.25, 0.25, down: true))
        at(1.6, mouse(.mouseMove, 0.30, 0.30))
        at(1.7, mouse(.mouseButton, 0.30, 0.30, down: false))
        at(1.9, mouse(.mouseButton, 0.6, 0.6, down: true, button: 1))
        at(2.0, mouse(.mouseButton, 0.6, 0.6, down: false, button: 1))
        var sc = InputEvent(kind: .scroll); sc.scrollY = -40
        at(2.2, sc)
        at(2.4, key(4, true)); at(2.45, key(4, false))       // h
        at(2.5, key(34, true)); at(2.55, key(34, false))     // i
        let cmd = UInt64(CGEventFlags.maskCommand.rawValue)
        var f = InputEvent(kind: .flags); f.keyCode = 55; f.modifierFlags = cmd
        at(2.7, f)
        at(2.75, key(1, true, cmd)); at(2.8, key(1, false, cmd))   // Cmd+S
        var f2 = InputEvent(kind: .flags); f2.keyCode = 55; f2.modifierFlags = 0
        at(2.85, f2)
        for (t, e) in steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.sendInput(e) }
        }
        log("input test scheduled (\(steps.count) events)")
    }

    func makeWindow(_ i: Int, _ info: DisplayInfo) -> StreamView {
        let screen = i < localScreens.count ? localScreens[i] : NSScreen.main!
        let w: NSWindow
        if copts.fullscreen {
            w = KeyableWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
            w.setFrame(screen.frame, display: true)
            w.level = .normal
            w.collectionBehavior = [.fullScreenNone, .canJoinAllSpaces]
            NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        } else {
            let vf = screen.visibleFrame
            let aspect = CGFloat(info.pixelWidth) / CGFloat(info.pixelHeight)
            let ww = vf.width * 0.6, wh = ww / aspect
            let r = NSRect(x: vf.minX + 40 + CGFloat(i) * 40, y: vf.maxY - wh - 40 - CGFloat(i) * 40, width: ww, height: wh)
            w = NSWindow(contentRect: r, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered,
                         defer: false)
            w.title = "\(copts.name ?? copts.host) — display \(i + 1)   (Ctrl+Opt+Shift+Q quits)"
            w.contentAspectRatio = NSSize(width: info.pixelWidth, height: info.pixelHeight)
        }
        w.isReleasedWhenClosed = false
        let v = StreamView(index: i, frame: w.contentView!.bounds)
        v.autoresizingMask = [.width, .height]
        v.videoSize = CGSize(width: info.pixelWidth, height: info.pixelHeight)
        v.configureTiles(info.tiles)
        if let m = v.metal {
            m.onPresented = { [weak self] decoded, captured, presented, probeSent in
                guard let self else { return }
                self.statsLock.lock()
                if i < self.stats.count {
                    let s = self.stats[i]
                    s.pres.append(Double(Int64(bitPattern: presented &- decoded)) / 1e6)
                    s.glass.append(Double(Int64(bitPattern: presented &- captured)) / 1e6)
                }
                self.statsLock.unlock()
                if probeSent > 0 { self.probe?.presented(sentNs: probeSent, presentedNs: presented) }
            }
        }
        v.hideLocalCursor = !copts.localCursor
        if let c = remoteCursor { v.setRemoteCursor(c) }
        v.send = { [weak self] e in self?.sendInput(e) }
        v.overlay.macName = copts.name ?? copts.host
        v.overlay.showStats = statsOverlay
        v.overlay.displayLabel = ack0Count > 1 ? "Display \(i + 1)" : (copts.name ?? copts.host)
        w.contentView!.addSubview(v)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(v)
        w.acceptsMouseMovedEvents = true
        windows.append(w)
        return v
    }

    func updateLockOverlay() {
        for v in views {
            let m = v.overlay
            if m.locked != remoteLocked { m.locked = remoteLocked }
            if m.typed != typedWhileLocked { m.typed = typedWhileLocked }
            if m.phase != lockPhase { m.phase = lockPhase }
        }
    }

    /// Main.
    func sendInput(_ e: InputEvent) {
        guard connected else { return }
        if heldInput != nil { heldInput!.append(e); return }
        if e.kind == .key, e.down, e.keyCode == 9,   // V
           CGEventFlags(rawValue: e.modifierFlags).contains(.maskCommand), let c = clipboard, c.pasteShouldWait() {
            holdPaste(e, c)
            return
        }
        deliverInput(e)
    }

    /// Main. A Cmd-V right after a copy: hold it, and any input after it, until the last chunk of that clipboard was
    /// handed to the connection (at most 1 s), so the host has it before the paste.
    func holdPaste(_ e: InputEvent, _ c: ClipboardSync) {
        heldInput = [e]
        holdGen += 1
        let gen = holdGen, t0 = nowNs()
        let release: (Bool) -> Void = { [weak self] timedOut in
            guard let self, self.holdGen == gen, let held = self.heldInput else { return }
            self.heldInput = nil
            log(String(format: "clipboard: paste held %.0f ms%@", Double(nowNs() - t0) / 1e6, timedOut ? " (timed out)" : ""))
            held.forEach { self.deliverInput($0) }
        }
        c.flushForPaste { DispatchQueue.main.async { release(false) } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { release(true) }
    }

    /// Main.
    func deliverInput(_ e: InputEvent) {
        guard connected else { return }
        if remoteLocked, e.kind == .key, e.down {
            let shortcut = CGEventFlags(rawValue: e.modifierFlags).intersection([.maskCommand, .maskControl]) != []
            switch e.keyCode {
            case 51: typedWhileLocked = max(0, typedWhileLocked - 1)        // Delete
            case 36, 76:                                                    // Return, Enter: submitted
                if typedWhileLocked > 0 {
                    lockPhase = .checking
                    // Still locked a few seconds later: the password was probably wrong.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                        guard let self, self.remoteLocked, self.lockPhase == .checking else { return }
                        self.lockPhase = .failed
                        self.updateLockOverlay()
                    }
                }
                typedWhileLocked = 0
            case 53: typedWhileLocked = 0                                   // Esc clears the field
            case 48, 123...126: break                                       // Tab, arrows
            default:
                if !shortcut { typedWhileLocked += 1; lockPhase = .typing }
            }
            updateLockOverlay()
        }
        conn.send(.input, e.encode())
    }

    func requestKeyframe(_ i: Int, tile: Int) {
        conn.send(.keyframeReq, Data([UInt8(i), UInt8(tile)]))
    }

    func startCapture() {
        let kc = KeyCapture()
        kc.isConnected = { [weak self] in self?.connected ?? false }
        kc.send = { [weak self] e in self?.sendInput(e) }
        kc.onQuit = { [weak self] in log("quit hotkey"); self?.quit() }
        kc.onHotkey = { [weak kc, weak self] in
            guard let kc, let self else { return }
            kc.active.toggle()
            log("capture \(kc.active ? "ON" : "OFF")")
            if !kc.active {
                self.sendInput(InputEvent(kind: .releaseAll))
                NSApp.presentationOptions = []
            } else if copts.fullscreen {
                NSApp.presentationOptions = [.hideDock, .hideMenuBar]
            }
            self.views.forEach { $0.keysHandledElsewhere = kc.active }
        }
        guard kc.install() else { return }
        kc.active = true
        views.forEach { $0.keysHandledElsewhere = true }
        keyCapture = kc
    }

    var lastStatsAt = Date()

    func printStats() {
        let now = Date(), dt = max(0.2, now.timeIntervalSince(lastStatsAt))
        lastStatsAt = now
        statsLock.lock()
        var parts: [String] = []
        var snaps: [StreamStats] = []
        let rtt = bestRtt == .max ? nil : Double(bestRtt) / 1e6
        func med(_ a: [Double]) -> Double? { a.isEmpty ? nil : a.sorted()[a.count / 2] }
        func p95(_ a: [Double]) -> Double? { a.isEmpty ? nil : a.sorted()[min(a.count - 1, a.count * 95 / 100)] }
        for (i, s) in stats.enumerated() {
            let fps = Int((Double(s.frames) / dt).rounded()), mbps = Double(s.bytes) * 8 / dt / 1e6
            parts.append(String(format: "d%d %dfps %.1fMbps", i, fps, mbps)
                         + " enc " + s.summary(s.enc) + " net " + s.summary(s.net) + " dec " + s.summary(s.dec)
                         + " total " + s.summary(s.total)
                         + (s.glass.isEmpty ? "" : " present " + s.summary(s.pres) + " glass " + s.summary(s.glass)))
            snaps.append(StreamStats(fps: fps, mbps: mbps, latency: med(s.total), latencyP95: p95(s.total),
                                     encode: med(s.enc), network: med(s.net), decode: med(s.dec), rtt: rtt,
                                     width: i < requests.count ? requests[i].width * requests[i].scale : 0,
                                     height: i < requests.count ? requests[i].height * requests[i].scale : 0,
                                     codec: copts.codec, path: streamPath))
            s.frames = 0; s.bytes = 0; s.enc = []; s.net = []; s.dec = []; s.total = []; s.pres = []; s.glass = []
        }
        statsLock.unlock()
        for v in views {
            if let m = v.metal {
                let c = m.takeCounts()
                parts.append("view\(v.index) metal presented=\(c.presented) dropped=\(c.dropped) shown=\(v.shownFrames)")
                if statsOverlay, v.index < snaps.count, v.overlay.stats != snaps[v.index] { v.overlay.stats = snaps[v.index] }
                continue
            }
            let r = v.displayLayer.sampleBufferRenderer
            parts.append("view\(v.index) renderer=\(r.status.rawValue)\(r.error.map { " err=\($0)" } ?? "") shown=\(v.shownFrames)")
            if statsOverlay, v.index < snaps.count, v.overlay.stats != snaps[v.index] { v.overlay.stats = snaps[v.index] }
        }
        if !parts.isEmpty {
            let io = conn.takeByteCounts()
            statsLock.lock(); let busy = netBusyNs; netBusyNs = 0; statsLock.unlock()
            log("stats (median/p95 ms): " + parts.joined(separator: " | ") + String(format: " rtt %.1fms", rtt ?? 0)
                + String(format: " rx %.0fMbps netbusy %.0f%%", Double(io.received) * 8 / dt / 1e6, Double(busy) / 1e9 / dt * 100))
        }
    }
}

// Menu with a quit item on Ctrl+Opt+Shift+Q (plain Cmd+Q goes to the remote).
func installMenu() {
    let main = NSMenu()
    let appItem = NSMenuItem()
    main.addItem(appItem)
    let m = NSMenu()
    let q = NSMenuItem(title: "Quit Remote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    q.keyEquivalentModifierMask = [.control, .option, .shift]
    m.addItem(q)
    appItem.submenu = m
    NSApp.mainMenu = main
}

/// Borderless windows can't become key by default, which would leave the keyboard dead in full screen.
final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
