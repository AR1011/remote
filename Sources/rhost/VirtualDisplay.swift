import Foundation
import CoreGraphics
import IOKit.pwr_mgt
import CVirtualDisplay
import Shared

/// Wraps the private CGVirtualDisplay SPI. The display exists while this object is alive.
final class VirtualDisplay {
    let display: CGVirtualDisplay
    let pointWidth: Int, pointHeight: Int, scale: Int
    let req: DisplayRequest
    private(set) var refresh: Double = 60

    var displayID: CGDirectDisplayID { display.displayID }
    var pixelWidth: Int { pointWidth * scale }
    var pixelHeight: Int { pointHeight * scale }

    /// `slot` picks the EDID serial/product id; the pool gives a replacement display a free slot so it can be
    /// created before the one it replaces is removed.
    let slot: Int

    init?(index: Int, req: DisplayRequest, slot: Int? = nil) {
        self.req = req
        self.slot = slot ?? index
        pointWidth = req.width; pointHeight = req.height; scale = max(1, min(2, req.scale))
        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue.global(qos: .userInteractive)
        desc.name = "Remote \(index + 1)"
        desc.maxPixelsWide = UInt32(req.width * scale)
        desc.maxPixelsHigh = UInt32(req.height * scale)
        // ~27" 16:9 panel; only affects reported DPI.
        let mmW = 597.0, mmH = mmW * Double(req.height) / Double(req.width)
        desc.sizeInMillimeters = CGSize(width: mmW, height: mmH)
        desc.vendorID = 0xEEEE
        desc.productID = UInt32(0x1234 + self.slot)
        desc.serialNum = UInt32(0x0001 + self.slot)
        desc.terminationHandler = { _, _ in log("virtual display \(index) terminated") }

        guard let d = CGVirtualDisplay(descriptor: desc) else {
            log("CGVirtualDisplay init failed")
            return nil
        }
        display = d

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = scale > 1 ? 1 : 0
        let refresh = CGFloat(req.refresh > 0 ? req.refresh : 60)
        // Mode sizes are in points when hiDPI is set.
        var modes = [CGVirtualDisplayMode(width: UInt32(req.width), height: UInt32(req.height), refreshRate: refresh)]
        if refresh != 60 {
            modes.append(CGVirtualDisplayMode(width: UInt32(req.width), height: UInt32(req.height), refreshRate: 60))
        }
        settings.modes = modes
        guard d.apply(settings) else {
            log("CGVirtualDisplay applySettings failed")
            return nil
        }
        log("virtual display \(index): id=\(d.displayID) \(req.width)x\(req.height)pt @\(scale)x \(Int(refresh))Hz")
        self.refresh = Double(refresh)
    }

    /// macOS tends to pick the 60Hz mode even when a faster one is offered; select ours explicitly.
    func selectMode(refresh: Double) {
        let modes = (CGDisplayCopyAllDisplayModes(displayID, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary)
                     as? [CGDisplayMode]) ?? []
        guard let m = modes.first(where: { $0.width == pointWidth && $0.height == pointHeight && $0.pixelWidth == pixelWidth
                                         && abs($0.refreshRate - refresh) < 1 }) else {
            log("virtual display: no \(pointWidth)x\(pointHeight)@\(Int(refresh)) mode with \(pixelWidth)px; have "
                + modes.map { "\($0.width)x\($0.height)/\($0.pixelWidth)px@\(Int($0.refreshRate))" }.joined(separator: " "))
            return
        }
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        CGConfigureDisplayWithDisplayMode(cfg, displayID, m, nil)
        let st = CGCompleteDisplayConfiguration(cfg, .forSession)
        log("virtual display: set mode \(m.width)x\(m.height) \(m.pixelWidth)px \(m.refreshRate)Hz -> \(st == .success ? "ok" : "error \(st.rawValue)")")
    }

    /// Global coordinates (points) of the display, for input mapping.
    var bounds: CGRect { CGDisplayBounds(displayID) }
}

/// Virtual displays outlive client sessions. With the lid closed and no real monitor, a Mac with no display at all
/// goes into Clamshell Sleep (PreventUserIdle* assertions don't stop it), and a network connection then only
/// DarkWakes it: screens off, lock screen not running, injected keys go nowhere. Keeping the displays up keeps the Mac
/// in proper clamshell mode (an external display is attached), and windows don't reshuffle on every connect.
/// The last layout is saved so the displays come back when rhost starts.
///
/// Idle mirroring: while no session runs and a physical display is online (built-in with the lid open, or a real
/// monitor), the kept virtual displays mirror it, so windows live only on screens someone can see. They still exist,
/// so closing the lid keeps clamshell mode instead of sleeping. A session un-mirrors them before capture starts.
/// All of this is decided in one place, `evaluate`, which runs on main and is debounced.
enum DisplayPool {
    private(set) static var displays: [VirtualDisplay] = []
    static var enabled = true
    private static let file = NSHomeDirectory() + "/.rremote-displays.json"
    /// True from a session's acquire to its release; idle mirroring is off meanwhile.
    private(set) static var inUse = false
    /// Probe only (RHOST_MIRROR_PROBE): treat this display as the physical one.
    static var probeTarget: CGDirectDisplayID = 0

    /// Reuse the current displays where the request matches, otherwise create new ones. Never lets the Mac drop to
    /// zero displays on the way: with the lid closed that is Clamshell Sleep (seen 2026-11-19 switching from both
    /// screens to one: the old pair was released first, the host slept ~11 s and the client timed out at the lock
    /// screen). So matching displays are kept by position, new ones are created while the old ones still exist (on
    /// free slots so serials don't clash), and only then are the leftovers released.
    /// A session (`forSession`) also un-mirrors the displays; wait with `whenReady` before capturing.
    static func acquire(_ reqs: [DisplayRequest], forSession: Bool = true) -> [VirtualDisplay]? {
        if forSession { inUse = true; pendingEval?.cancel() }
        var k = 0
        while k < reqs.count && k < displays.count && same(displays[k].req, reqs[k]) { k += 1 }
        if k == reqs.count && k == displays.count {
            log("reusing \(displays.count) virtual display(s)")
            if forSession { setMirror(of: displays.map(\.displayID), to: kCGNullDirectDisplay, why: "session start") }
            return displays
        }
        if !displays.isEmpty {
            var id: IOPMAssertionID = 0   // stay fully awake while the display set changes
            IOPMAssertionDeclareUserActivity("rhost: change displays" as CFString, kIOPMUserActiveLocal, &id)
        }
        var out = Array(displays.prefix(k))
        var used = Set(displays.map(\.slot))
        for i in k..<reqs.count {
            let slot = (i...).first { !used.contains($0) } ?? i
            guard let vd = VirtualDisplay(index: i, req: reqs[i], slot: slot) else { return nil }
            used.insert(slot)
            out.append(vd)
        }
        if k < displays.count { log("kept \(k) virtual display(s), released \(displays.count - k), created \(reqs.count - k)") }
        displays = out   // drops the old ones that weren't kept
        if let d = try? JSONEncoder().encode(reqs) { try? d.write(to: URL(fileURLWithPath: file)) }
        if forSession { setMirror(of: out.prefix(k).map(\.displayID), to: kCGNullDirectDisplay, why: "session start") }
        return out
    }

    /// At startup: bring back the last layout so the Mac has a display before any client connects.
    static func restore(attempt: Int = 1) {
        guard enabled, displays.isEmpty, let d = try? Data(contentsOf: URL(fileURLWithPath: file)),
              let reqs = try? JSONDecoder().decode([DisplayRequest].self, from: d), !reqs.isEmpty else { return }
        var id: IOPMAssertionID = 0   // full wake, in case we were started during a DarkWake
        IOPMAssertionDeclareUserActivity("rhost: restore displays" as CFString, kIOPMUserActiveLocal, &id)
        log("restoring \(reqs.count) virtual display(s) from \(file) (attempt \(attempt))")
        if acquire(reqs, forSession: false) != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard !inUse else { return }
                displays.forEach { $0.selectMode(refresh: $0.refresh) }
                scheduleEvaluate(after: 0.5, why: "startup")   // lid open: mirror right away
            }
        } else if attempt < 30 {
            // Fails right after a previous rhost exits (its displays are still being removed) or mid-DarkWake.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { restore(attempt: attempt + 1) }
        }
    }

    /// After a session: keep them (default) or drop them. Kept ones go back to mirroring if a physical display is on.
    static func release() {
        inUse = false
        if !enabled { displays = []; return }
        scheduleEvaluate(after: 1.5, why: "session ended")   // a reconnecting client usually arrives before this
    }
    static func releaseAll() { inUse = false; pendingEval?.cancel(); displays = [] }

    // MARK: idle mirroring

    /// Calls `body` on main once every pool display is unmirrored, active and at its point size, or after `timeout`.
    /// The window server applies a mirror change asynchronously; capturing mid-reconfigure gets the wrong size.
    static func whenReady(minDelay: Double = 0.5, timeout: Double = 4, _ body: @escaping () -> Void) {
        let start = Date()
        var unmirroredAt: Date?
        // Unmirrored and active; the point size too, unless it hasn't followed 1 s later (the caller's selectMode
        // sets the mode anyway).
        func ready() -> Bool {
            let free = displays.allSatisfy {
                CGDisplayMirrorsDisplay($0.displayID) == kCGNullDirectDisplay && CGDisplayIsActive($0.displayID) != 0
            }
            guard free else { unmirroredAt = nil; return false }
            if unmirroredAt == nil { unmirroredAt = Date() }
            let sized = displays.allSatisfy { vd in
                let b = CGDisplayBounds(vd.displayID)
                return Int(b.width) == vd.pointWidth && Int(b.height) == vd.pointHeight
            }
            return sized || Date().timeIntervalSince(unmirroredAt!) > 1
        }
        func poll() {
            let waited = Date().timeIntervalSince(start)
            if ready() || waited > timeout {
                if waited > timeout { log("display pool: not settled after \(timeout)s: \(describe())") }
                else { log(String(format: "display pool: settled after %.2fs", waited)) }
                body(); return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + minDelay, execute: poll)
    }

    /// The display the idle virtual displays should mirror: the built-in, else the first other real display.
    /// Excludes ours (also a previous rhost's, still going away), mirrors, and macOS's own headless fallback display
    /// (vendor 'unkn', model 'virt', seen 2026-11-21 with the lid closed and no virtual display), which vanishes as
    /// soon as any other display exists.
    static func physicalDisplay() -> CGDirectDisplayID? {
        if probeTarget != 0 { return CGDisplayIsOnline(probeTarget) != 0 ? probeTarget : nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &n) == .success else { return nil }
        let ours = Set(displays.map(\.displayID))
        let real = ids.prefix(Int(n)).filter { d in
            !ours.contains(d) && CGDisplayVendorNumber(d) != 0xEEEE && CGDisplayIsActive(d) != 0
                && CGDisplayMirrorsDisplay(d) == kCGNullDirectDisplay
                && !(CGDisplayVendorNumber(d) == 0x756E_6B6E && CGDisplayModelNumber(d) == 0x7669_7274)
        }
        return real.first { CGDisplayIsBuiltin($0) != 0 } ?? real.first
    }

    private static var pendingEval: DispatchWorkItem?
    private static var lastAttempt: (target: CGDirectDisplayID, count: Int) = (0, 0)

    static func scheduleEvaluate(after: Double, why: String) {
        pendingEval?.cancel()
        let w = DispatchWorkItem { evaluate(why: why) }
        pendingEval = w
        DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: w)
    }

    /// Idle only: make every pool display mirror the physical display, or none if there is none. Compares with the
    /// current state first, so the reconfiguration callbacks our own change causes end here as no-ops.
    private static func evaluate(why: String) {
        guard enabled, !inUse, !displays.isEmpty else { return }
        let target = physicalDisplay() ?? kCGNullDirectDisplay
        let wrong = displays.map(\.displayID).filter { CGDisplayMirrorsDisplay($0) != target }
        guard !wrong.isEmpty else { lastAttempt = (target, 0); return }
        // A change that doesn't take would otherwise be retried on every reconfiguration callback.
        lastAttempt = lastAttempt.target == target ? (target, lastAttempt.count + 1) : (target, 1)
        guard lastAttempt.count <= 3 else {
            if lastAttempt.count == 4 { log("display pool: giving up mirroring to \(target) (\(why)): \(describe())") }
            return
        }
        setMirror(of: wrong, to: target, why: why)
    }

    /// One transaction for all of them. `.forAppOnly`: nothing outlives rhost, even if it is killed while mirrored.
    private static func setMirror(of ids: [CGDirectDisplayID], to master: CGDirectDisplayID, why: String) {
        let ids = ids.filter { CGDisplayMirrorsDisplay($0) != master }
        guard !ids.isEmpty else { return }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { log("display pool: begin configuration failed"); return }
        var err = CGError.success
        for id in ids where err == .success { err = CGConfigureDisplayMirrorOfDisplay(cfg, id, master) }
        if err != .success { CGCancelDisplayConfiguration(cfg); log("display pool: configure mirror failed \(err.rawValue)"); return }
        let st = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        let what = master == kCGNullDirectDisplay ? "un-mirror" : "mirror onto \(master)"
        log("display pool: \(what) \(ids) (\(why)) -> \(st == .success ? "ok" : "error \(st.rawValue)")")
    }

    static func describe() -> String {
        displays.map { vd in
            let b = CGDisplayBounds(vd.displayID)
            return "\(vd.displayID): mirrors=\(CGDisplayMirrorsDisplay(vd.displayID)) active=\(CGDisplayIsActive(vd.displayID)) \(Int(b.width))x\(Int(b.height))"
        }.joined(separator: ", ")
    }

    /// Re-evaluate idle mirroring when displays come and go (lid, monitor). Runs for every change, ours included;
    /// `evaluate` ignores the ones that already match.
    static func watchReconfiguration() {
        let cb: CGDisplayReconfigurationCallBack = { _, flags, _ in
            guard !flags.contains(.beginConfigurationFlag) else { return }
            let relevant: CGDisplayChangeSummaryFlags = [.addFlag, .removeFlag, .enabledFlag, .disabledFlag,
                                                         .mirrorFlag, .unMirrorFlag]
            guard !flags.isDisjoint(with: relevant) else { return }
            // Delivered on the main run loop; hop anyway, and coalesce the burst one change produces.
            DispatchQueue.main.async { if !DisplayPool.inUse { DisplayPool.scheduleEvaluate(after: 1.0, why: "display change") } }
        }
        CGDisplayRegisterReconfigurationCallback(cb, nil)
    }

    private static func same(_ a: DisplayRequest, _ b: DisplayRequest) -> Bool {
        a.width == b.width && a.height == b.height && max(1, min(2, a.scale)) == max(1, min(2, b.scale))
            && (a.refresh > 0 ? a.refresh : 60) == (b.refresh > 0 ? b.refresh : 60)
    }
}
