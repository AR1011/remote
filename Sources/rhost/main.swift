import Foundation
import AppKit
import Network
import Shared
import IOKit.pwr_mgt
import Pairing
import HostServiceAPI

// rhost: the hosting helper ("Remote Host", nested in Remote.app), on the Mac being controlled.
// It runs only under launchd (RHOST_LAUNCHD=1: the SMAppService agent dev.remote.host, or the dev agent
// dev.remote.rhost of scripts/deploy-host.sh) or with --foreground. It has no menu bar item: the UI shows its state
// through XPC (HostXPCServer.swift). Admission, pairing and the listener are in HostController.swift.
//   --foreground      run outside launchd (dev and tests; no XPC)
//   --open-pairing    open a pairing window once listening (dev; RHOST_DEV_PAIRCODE=1 with --foreground logs the code,
//                     and SIGUSR1 opens a new window: scripts/e2e-pairing.sh). These hooks exist only in builds with
//                     REMOTE_DEV_TOOLS (debug, or DEV_TOOLS=1 scripts/bundle.sh).
//   --port N          listen port (default 7878)
//   --synthetic       stream a generated test pattern instead of the screen (no permissions needed)
//   --test-window     put an animated window on each virtual display (gives SCK changing content)
//   --spike-vd WxH@S  just create one virtual display, print info, keep it for 20s, exit
//   --no-cursor       don't draw the remote cursor into the stream
//   --tiles CxR       encode each display as CxR tiles, sending only changed ones (default 2x2; env RHOST_TILES)
//   --drop-displays   remove the virtual displays when the client disconnects (default: keep them, see DisplayPool)

struct HostOptions {
    var port: UInt16 = defaultPort
    var synthetic = false
    var testWindow = false
    var testNoise = false
    var testTextEdit = false
    var showsCursor = true
    var spikeVD: String?
    var tileCols = 2, tileRows = 2
    var keepDisplays = true
    /// --test-blast: keep the send path full of filler messages (no encoder) to measure the transport alone.
    var testBlast = false
    var foreground = false
    var openPairing = false
}

extension HostOptions {
    mutating func setTiles(_ s: String?) {
        guard let p = s?.split(separator: "x").compactMap({ Int($0) }), p.count == 2, (1...8).contains(p[0]), (1...8).contains(p[1])
        else { return }
        tileCols = p[0]; tileRows = p[1]
    }
}

func parseHostArgs() -> HostOptions {
    var o = HostOptions()
    o.setTiles(ProcessInfo.processInfo.environment["RHOST_TILES"])
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--port": o.port = UInt16(it.next() ?? "") ?? o.port
        case "--synthetic": o.synthetic = true
        case "--test-window": o.testWindow = true
        case "--test-textedit": o.testTextEdit = true
        case "--test-noise": o.testWindow = true; o.testNoise = true
        case "--no-cursor": o.showsCursor = false
        case "--spike-vd": o.spikeVD = it.next()
        case "--tiles": o.setTiles(it.next())
        case "--test-blast": o.testBlast = true
        case "--drop-displays": o.keepDisplays = false
        case "--foreground": o.foreground = true
        case "--open-pairing": o.openPairing = true
        default: log("unknown arg \(a)")
        }
    }
    return o
}

let opts = parseHostArgs()
let hostQueue = DispatchQueue(label: "host", qos: .userInteractive)

/// One connected client.
final class Session {
    let conn: MsgConn
    var displays: [VirtualDisplay] = []
    var sources: [FrameSource] = []
    var encoders: [TiledEncoder] = []
    var testWindows: [TestWindow] = []
    let injector = InputInjector()
    var statsTimer: DispatchSourceTimer?
    var dropped = 0
    /// Video bytes sent but not yet acknowledged by the client. Bounds latency to ~RTT + 1 frame,
    /// unlike the local send queue, which can't see bytes sitting in the kernel socket buffer.
    let ackLock = NSLock()
    var unacked = 0
    var unackedLimit = 250_000
    var powerAssertion: IOPMAssertionID = 0
    var started = false
    var cursorWatcher: CursorWatcher?
    var lastStatus: HostStatus?
    /// Key-downs injected while the lock screen is up (count only, never key codes).
    var lockedKeys = 0
    /// The pair record's device ID.
    let peerID: String
    /// Main. The hash of the pair key it was admitted with: a different key in the store later ends the session.
    var keyHash: String?
    let peerName: String
    /// Main. What the UI's host card shows.
    var info: HostSessionInfo
    /// hostQueue. Last message from the client (it pings every 500 ms): none for 15 s ends the session.
    var lastHeardNs = nowNs()
    /// hostQueue. The client's pathInfo: wan and its min RTT feed unackedLimit.
    var path: PathInfo?
    /// Clipboard sync, when the hello asked for it and "Share clipboard" is on here (nil otherwise: clipboard
    /// messages are ignored). Started just before the helloAck; it reads nothing while the host is locked.
    let clipboard: ClipboardSync?

    /// Takes over an admitted connection, whose first message was this hello.
    init(_ p: PendingConn, hello h: Hello, record: PairRecord, name: String) {
        conn = p.msg
        peerID = record.peerDeviceID
        peerName = name
        var kind = record.kind
        if let k = h.clientKind, k != .unknown { kind = k }
        info = HostSessionInfo(peerDeviceID: record.peerDeviceID, peerName: name, address: p.host, displays: h.displays,
                               codec: h.codec, bitrateMbps: h.bitrateMbps, since: Date(), peerKind: kind)
        let shareHere = ClipboardSetting.enabled
        if h.clipboard == true && shareHere {
            let c = p.msg
            clipboard = ClipboardSync(side: "host", send: { [weak c] d in c?.send(.clipboard, d) }, writeQueue: .main,
                                      mayRead: { !Session.screenLocked(unknownIsLocked: true) })
        } else {
            clipboard = nil
            log("clipboard: off for this session (" + (h.clipboard == true ? "Share clipboard is off here" : "the client didn't ask") + ")")
        }
        hostQueue.async {
            p.attach(onMessage: { [weak self] t, d in self?.onMessage(t, d) },
                     onClose: { [weak self] why in
                         log("client closed: \(why)")
                         DispatchQueue.main.async { self?.teardown() }
                     })
        }
        wake("client connected")
        DispatchQueue.main.async { self.setup(h) }
    }

    /// Force a full wake (display on). A connection arriving while the Mac sleeps only DarkWakes it.
    private var lastWake = Date.distantPast
    func wake(_ why: String) {
        guard Date().timeIntervalSince(lastWake) > 5 else { return }
        lastWake = Date()
        var id: IOPMAssertionID = 0
        let r = IOPMAssertionDeclareUserActivity("rhost: \(why)" as CFString, kIOPMUserActiveLocal, &id)
        if why == "client connected" { log("declared user activity (\(why)): \(r == kIOReturnSuccess ? "ok" : "error \(r)")") }
    }

    func onMessage(_ t: MsgType, _ d: Data) {
        lastHeardNs = nowNs()
        switch t {
        case .clipboard:
            // Written on main, like input below, so a paste that arrives after it sees it.
            if let c = clipboard { c.receive(d) } else if !ignoredClipboard {
                ignoredClipboard = true
                log("clipboard: ignored a clipboard message (sync not agreed for this session)")
            }
        case .input:
            if let e = InputEvent.decode(d) {
                if e.kind == .key && e.down && lastStatus?.locked == true { lockedKeys += 1 }
                let traced = Trace.on && e.kind == .mouseButton && e.down && e.display == 0
                if traced { Trace.received() }
                DispatchQueue.main.async { self.wake("input"); self.injector.handle(e); if traced { Trace.injected() } }
            }
        case .keyframeReq:
            let i = Int(d.first ?? 0)
            let tile = d.count > 1 ? Int(d[d.startIndex + 1]) : nil
            if i < encoders.count { encoders[i].requestKeyframe(tile: tile) }
        case .frameAck:
            var r = ByteReader(d)
            if let n = r.u32() { ackLock.lock(); unacked = max(0, unacked - Int(n)); ackLock.unlock() }
            encoders.forEach { $0.pump() }   // tiles held back by backpressure
        case .ping:
            var w = ByteWriter(); w.bytes(d); w.u64(nowNs())
            conn.send(.pong, w.data)
        case .pathInfo:
            guard let pi = try? JSONDecoder().decode(PathInfo.self, from: d) else { return }
            if path?.wan != pi.wan || path?.relayed != pi.relayed {
                log("path: wan=\(pi.wan) relayed=\(pi.relayed) rtt=\(String(format: "%.1f", pi.rttMs))ms")
            }
            path = pi
            updateUnackedLimit()
            DispatchQueue.main.async { self.info.rttMs = pi.rttMs; HostController.shared.publish() }
        default: break
        }
    }

    /// hostQueue.
    var bitrateMbps = 0
    var displayCount = 1
    var ignoredClipboard = false

    /// hostQueue. ~50ms of video at the target bitrate, at least 250KB so a keyframe can be in flight; on a WAN path
    /// also 1.5 x bitrate x min RTT (250 KB at 200 ms RTT would cap the stream at ~10 Mbps). On a LAN that term is 0.
    func updateUnackedLimit() {
        let bytesPerSec = Double(bitrateMbps) * 1_000_000 / 8
        let wanTerm = path.map { $0.wan ? Int(bytesPerSec * $0.rttMs / 1000 * 1.5) : 0 } ?? 0
        let limit = max(250_000, bitrateMbps * 1_000_000 / 8 / 20, wanTerm)
        ackLock.lock(); unackedLimit = limit; ackLock.unlock()
        // Until the first pathInfo (2 s) the path is unknown: no 20 Mbps floor.
        clipboard?.setRate(sessionMbps: bitrateMbps * displayCount, wanOrRelayed: path.map { $0.wan || $0.relayed } ?? true)
    }

    func setup(_ h: Hello) {
        guard !started, !ended else { return }
        started = true
        log("hello: \(h.displays.count) displays codec=\(h.codec) bitrate=\(h.bitrateMbps)Mbps localCursor=\(h.localCursor)")
        if h.localCursor && !opts.synthetic {
            let cw = CursorWatcher()
            cw.onChange = { [weak self] d in self?.conn.send(.cursor, d) }
            cursorWatcher = cw
        }
        IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), "rhost streaming" as CFString, &powerAssertion)
        var infos: [DisplayInfo] = []
        for (i, req) in h.displays.enumerated() {
            let pw = req.width * req.scale, ph = req.height * req.scale
            let src: FrameSource
            if opts.synthetic {
                src = SyntheticSource(index: i, width: pw, height: ph, fps: req.refresh > 0 ? req.refresh : 60)
            } else {
                if displays.isEmpty {
                    guard let vds = DisplayPool.acquire(h.displays) else { conn.close("virtual display failed"); return }
                    displays = vds
                }
                let vd = displays[i]
                if i == 0 {
                    Trace.displayID = vd.displayID
                    let p = ProbeGeometry.patch, k = CGFloat(req.scale)
                    Trace.patchPx = CGRect(x: p.minX * k, y: p.minY * k, width: p.width * k, height: p.height * k)
                }
                src = ScreenSource(displayID: vd.displayID, width: vd.pixelWidth, height: vd.pixelHeight,
                                   showsCursor: opts.showsCursor && !h.localCursor, fps: req.refresh > 0 ? req.refresh : 60)
            }
            guard let enc = TiledEncoder(display: i, width: pw, height: ph, cols: opts.tileCols, rows: opts.tileRows,
                                         codec: h.codec, bitrateMbps: h.bitrateMbps, fps: req.refresh > 0 ? req.refresh : 60,
                                         displays: h.displays.count) else {
                conn.close("encoder failed"); return
            }
            enc.onPacket = { [weak self] pkt in
                guard let self else { return }
                self.ackLock.lock(); self.unacked += pkt.count; self.ackLock.unlock()
                self.conn.send(.video, pkt)
            }
            let maxInFlight = max(2_000_000, h.bitrateMbps * 1_000_000 / 8 / 10)  // ~100ms of video
            enc.canSend = { [weak self] in
                guard let self else { return false }
                self.ackLock.lock(); let un = self.unacked, limit = self.unackedLimit; self.ackLock.unlock()
                return self.conn.inFlightBytes <= maxInFlight && un <= limit
            }
            src.onFrame = { [weak enc] pb, cap, dirty in enc?.submit(pb, captureNs: cap, dirtyRects: dirty) }
            sources.append(src)
            encoders.append(enc)
            infos.append(DisplayInfo(index: i, pixelWidth: pw, pixelHeight: ph, tileCols: opts.tileCols, tileRows: opts.tileRows))
        }
        // Same value as before pathInfo existed: max(250 KB, ~50 ms of video); see updateUnackedLimit.
        let limit0 = max(250_000, h.bitrateMbps * 1_000_000 / 8 / 20)
        ackLock.lock(); unackedLimit = limit0; ackLock.unlock()
        hostQueue.async { self.bitrateMbps = h.bitrateMbps; self.displayCount = max(1, h.displays.count); self.updateUnackedLimit() }
        injector.displayBounds = { [weak self] i in
            guard let self, i < self.displays.count else { return nil }
            return self.displays[i].bounds
        }
        if !opts.synthetic && !InputInjector.checkTrusted(prompt: true) {
            log("WARNING: no Accessibility permission; input will be ignored")
        }
        // Before the ack: the client may send its clipboard as soon as it has it.
        clipboard?.start()
        conn.sendJSON(.helloAck, HelloAck(displays: infos, codec: h.codec, source: opts.synthetic ? "synthetic" : "screen",
                                          hostKind: MacKind.current, clipboard: clipboard != nil))
        // Give the window server a moment to configure the new (or just un-mirrored) displays before capturing.
        let begin: (@escaping () -> Void) -> Void = opts.synthetic ? { $0() } : { DisplayPool.whenReady($0) }
        begin {
            guard !self.ended else { return }
            for vd in self.displays {
                vd.selectMode(refresh: vd.refresh)
                if let m = CGDisplayCopyDisplayMode(vd.displayID) {
                    log("display \(vd.displayID) active mode: \(m.width)x\(m.height)pt \(m.pixelWidth)x\(m.pixelHeight)px \(m.refreshRate)Hz")
                }
                let all = (CGDisplayCopyAllDisplayModes(vd.displayID, nil) as? [CGDisplayMode]) ?? []
                log("display \(vd.displayID) modes: " + all.map { "\($0.width)x\($0.height)@\(Int($0.refreshRate))" }.joined(separator: " "))
            }
            if !self.displays.isEmpty {
                WindowGather.sessionDisplays = self.displays.map(\.displayID)
                // While the screen is locked AX reports no windows (2026-11-21): gather once it is unlocked instead.
                if Session.screenLocked() { self.gatherAfterUnlock = true; log("gather: screen locked, deferred until unlock") }
                else { WindowGather.gather(into: WindowGather.sessionDisplays) }
            }
            if opts.testWindow { self.testWindows = self.displays.map { TestWindow(displayID: $0.displayID, noise: opts.testNoise, hz: h.displays.first?.refresh ?? 60) } }
            self.sources.forEach { $0.start() }
            self.cursorWatcher?.start()
            if opts.testTextEdit, let vd = self.displays.first { TestTextEdit.open(on: vd.bounds) }
        }
        if opts.testBlast { startBlast() }
        let t = DispatchSource.makeTimerSource(queue: hostQueue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.printStats()
            if nowNs() &- self.lastHeardNs > 15_000_000_000 { self.conn.close("no ping or ack from the client for 15 s") }
        }
        t.resume()
        statsTimer = t
        let st = DispatchSource.makeTimerSource(queue: hostQueue)
        st.schedule(deadline: .now(), repeating: 0.5)
        st.setEventHandler { [weak self] in self?.checkStatus() }
        st.resume()
        statusTimer = st
    }

    var statusTimer: DispatchSourceTimer?
    /// Main only. The session-start gather was skipped because the screen was locked.
    var gatherAfterUnlock = false

    /// `unknownIsLocked`: what no session dictionary means. The clipboard passes true, so it reads nothing then.
    static func screenLocked(unknownIsLocked: Bool = false) -> Bool {
        #if REMOTE_DEV_TOOLS
        // Test hook (scripts/e2e-pairing.sh): RHOST_TEST_LOCKED_FILE=<path>, locked while that file exists.
        if let f = hostEnv["RHOST_TEST_LOCKED_FILE"], !f.isEmpty { return FileManager.default.fileExists(atPath: f) }
        #endif
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return unknownIsLocked }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? ((d["CGSSessionScreenIsLocked"] as? Int) ?? 0 != 0)
    }

    func checkStatus() {
        let locked = Session.screenLocked()
        let s = HostStatus(locked: locked)
        guard s != lastStatus else { return }
        lastStatus = s
        log("status: locked=\(locked)" + (locked ? "" : " (keys typed while locked: \(lockedKeys))"))
        // A copy made during the lock is never sent, even one no clipboard poll saw; locking stops a transfer.
        clipboard?.resync(locked: locked)
        if locked { lockedKeys = 0 } else {
            DispatchQueue.main.async {
                guard self.gatherAfterUnlock, !self.ended, !WindowGather.sessionDisplays.isEmpty else { return }
                self.gatherAfterUnlock = false
                WindowGather.gather(into: WindowGather.sessionDisplays)
            }
        }
        conn.sendJSON(.status, s)
    }

    var blastTimer: DispatchSourceTimer?
    /// --test-blast: top the connection up to 4 MB of queued 256 KB filler messages every millisecond.
    func startBlast() {
        let chunk = Data(count: 256 << 10)
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "blast", qos: .userInitiated))
        t.schedule(deadline: .now() + 1, repeating: .milliseconds(1))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            while self.conn.inFlightBytes < 4 << 20 { self.conn.send(.filler, chunk) }
        }
        t.resume()
        blastTimer = t
        log("test-blast: filling the connection with 256 KB filler messages")
    }

    func printStats() {
        let io = conn.takeByteCounts()
        let parts = encoders.map { e -> String in
            let s = e.takeStats()
            return String(format: "d%d %dfps %.1ftiles/grp %.1fMbps enc%.2fms cap%d held%d", e.display, s.groups / 2,
                          s.groups > 0 ? Double(s.tiles) / Double(s.groups) : 0, Double(s.bytes) * 8 / 2 / 1e6, s.avgEncMs,
                          s.captures / 2, s.refused / 2)
        }
        let sck = sources.compactMap { $0 as? ScreenSource }.map { s -> String in
            var r = "sck c\(s.completeFrames / 2)/i\(s.idleFrames / 2)"; s.resetCounts()
            if let lag = s.takeLagMedian() { r += String(format: " lag%.1fms", lag) }
            return r
        }.joined(separator: " ")
        let hz = displays.map { vd in CGDisplayCopyDisplayMode(vd.displayID).map { "\(Int($0.refreshRate))" } ?? "?" }
            .joined(separator: "/")
        log("stats: \(parts.joined(separator: " | ")) \(sck) hz=\(hz) therm=\(ProcessInfo.processInfo.thermalState.rawValue) dropped=\(dropped) inflight=\(conn.inFlightBytes) unacked=\(unacked) tx=\(String(format: "%.0f", Double(io.sent) * 8 / 2 / 1e6))Mbps")
        dropped = 0
    }

    /// Teardown runs once: the "replaced by new client" path and the old connection's onClose both call it, and a
    /// second DisplayPool.release() would end the next session's claim on the displays.
    var ended = false
    func teardown() {
        guard !ended else { return }
        ended = true
        if lastStatus?.locked == true { log("session ended while locked (keys typed while locked: \(lockedKeys))") }
        statsTimer?.cancel()
        statusTimer?.cancel()
        cursorWatcher?.stop(); cursorWatcher = nil
        clipboard?.stop()
        TestTextEdit.close()
        sources.forEach { $0.stop() }
        injector.releaseAll()
        testWindows.forEach { $0.close() }
        testWindows = []
        sources = []; encoders = []
        if !displays.isEmpty { WindowGather.sessionDisplays = [] }
        displays = []
        if !opts.synthetic { DisplayPool.release() }   // keeps them unless --drop-displays; idle mirroring again
        if powerAssertion != 0 { IOPMAssertionRelease(powerAssertion); powerAssertion = 0 }
        if current === self { current = nil }
        HostController.shared?.publish()
    }
}

/// Main. The running session, if any.
var current: Session?

func spikeVirtualDisplay(_ spec: String) {
    // "1920x1080@2"
    let parts = spec.split(whereSeparator: { $0 == "x" || $0 == "@" }).compactMap { Int($0) }
    guard parts.count >= 2 else { log("bad spec"); exit(2) }
    let req = DisplayRequest(width: parts[0], height: parts[1], scale: parts.count > 2 ? parts[2] : 1, refresh: 60)
    guard let vd = VirtualDisplay(index: 0, req: req) else { exit(3) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        let id = vd.displayID
        log("spike: displayID=\(id) bounds=\(vd.bounds) online=\(CGDisplayIsOnline(id)) active=\(CGDisplayIsActive(id))")
        if let m = CGDisplayCopyDisplayMode(id) {
            log("spike: mode \(m.width)x\(m.height)pt \(m.pixelWidth)x\(m.pixelHeight)px \(m.refreshRate)Hz")
        }
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        log("spike: active displays = \(count)")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { _ = vd; log("spike: done"); exit(0) }
}


// MARK: - Lifecycle

let hostEnv = ProcessInfo.processInfo.environment
/// RHOST_LAUNCHD=1: the SMAppService agent (dev.remote.host) or the dev agent (dev.remote.rhost) started us.
let underLaunchd = hostEnv["RHOST_LAUNCHD"] == "1"
/// launchd puts the job label in XPC_SERVICE_NAME.
let launchdLabel = hostEnv["XPC_SERVICE_NAME"] ?? ""
let isAppServiceJob = launchdLabel == HostPaths.agentLabel

// The SMAppService job has no StandardErrorPath (its plist can't name the user's home): log to a file ourselves.
if isAppServiceJob || hostEnv["RHOST_LOG"] != nil {
    let path = hostEnv["RHOST_LOG"] ?? NSHomeDirectory() + "/Library/Logs/Remote Host.log"
    if freopen(path, "a", stderr) != nil { setvbuf(stderr, nil, _IOLBF, 0) }
}

// Clean up virtual displays on SIGTERM/SIGINT: exiting releases them. There is no menu bar item any more, so
// MenuBarAgent has nothing to relaunch us for (the UI owns the one status item).
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler {
        log("signal \(sig), exiting"); current?.teardown(); DisplayPool.releaseAll()
        NSApp.terminate(nil)
    }
    s.resume()
    signalSources.append(s)
}

#if REMOTE_DEV_TOOLS
if let i = CommandLine.arguments.firstIndex(of: "--key-probe") { KeyProbe.run(Array(CommandLine.arguments[(i + 1)...])) }
#endif

// Started by launchd, or by hand with --foreground; anything else (a double-click on Remote Host.app, a bare
// relaunch) exits at once.
guard underLaunchd || opts.foreground || opts.spikeVD != nil else {
    log("rhost runs under launchd (Remote turns hosting on) or with --foreground: exiting")
    exit(0)
}
// The dev agent and the SMAppService agent claim the same Mach service; the dev agent wins. A clean exit is not
// restarted (KeepAlive SuccessfulExit=false).
if isAppServiceJob && FileManager.default.fileExists(atPath: HostPaths.devAgentPlist.path) {
    log("the dev LaunchAgent \(HostPaths.devAgentLabel) is installed, so it hosts: exiting")
    exit(0)
}
// One rhost at a time: a lock at a fixed path, so the dev agent, the SMAppService agent and --foreground runs
// exclude each other. The pidfile (for scripts) is written only by the lock holder.
let lockPath = HostPaths.file("host.lock").path
let pidFile = hostEnv["RHOST_PIDFILE"] ?? HostPaths.file("host.pid").path
let instanceLock = open(lockPath, O_CREAT | O_RDWR, 0o600)   // held (never closed) until exit
if instanceLock < 0 {
    log("WARNING: cannot open \(lockPath) (\(String(cString: strerror(errno)))); no single-instance lock")
} else if flock(instanceLock, LOCK_EX | LOCK_NB) != 0 {
    let other = (try? String(contentsOfFile: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    log("another rhost holds \(lockPath) (pidfile: \(other ?? "none")): exiting")
    exit(underLaunchd ? 75 : 0)   // non-zero: launchd tries again after its throttle interval
}
try? "\(getpid())\n".write(toFile: pidFile, atomically: true, encoding: .utf8)
log("rhost pid \(getpid())" + (underLaunchd ? " under launchd (\(launchdLabel))" : "") + ", args: \(CommandLine.arguments.dropFirst().joined(separator: " "))")
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// Background accessory apps get App Nap: timers and capture get throttled to ~1fps. Opt out.
let napActivity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "rhost streaming")
var xpcServer: HostXPCServer?
if let spec = opts.spikeVD { spikeVirtualDisplay(spec) } else {
    DisplayPool.enabled = opts.keepDisplays && !opts.synthetic
    DisplayPool.watchReconfiguration()
    DisplayPool.restore()
    let host = HostController()
    HostController.shared = host
    // Dev only (scripts/e2e-pairing.sh): with --foreground and RHOST_DEV_PAIRCODE=1, SIGUSR1 opens a new pairing
    // window (the code goes to the log). There is no XPC in that mode, so this stands in for the UI's "Pair…".
    // Installed before start(): the listener logs "listening" from its own queue, and the test may signal at once
    // (the default action would kill us); the handler runs on the main queue once the run loop starts.
    #if REMOTE_DEV_TOOLS
    if opts.foreground && hostEnv["RHOST_DEV_PAIRCODE"] == "1" {
        signal(SIGUSR1, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        s.setEventHandler { log("SIGUSR1: opening a pairing window"); _ = HostController.shared.openPairing() }
        s.resume()
        signalSources.append(s)
    }
    #endif
    host.start()
    // The launch path (launchd vs LaunchServices) must not change what TCC grants us.
    log("permissions: screen recording=\(CGPreflightScreenCaptureAccess()) accessibility=\(AXIsProcessTrusted())")
    // Hosting is on (we run): ask for what's missing now, not when the UI starts.
    host.requestMissingPermissions()
    if underLaunchd {
        let x = HostXPCServer()
        host.onSnapshot = { [weak x] s in x?.broadcast(s) }
        x.start()
        xpcServer = x
    } else {
        log("xpc: off (--foreground; the Mach service needs a launchd job)")
    }
    let poll = Timer(timeInterval: 2, repeats: true) { _ in HostController.shared.publish() }
    RunLoop.main.add(poll, forMode: .common)
    MirrorProbe.startIfRequested()
}
app.run()
