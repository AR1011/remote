import AppKit
import ApplicationServices
import Shared

/// Hidden test hook for idle mirroring (env RHOST_MIRROR_PROBE=1). Polls ~/remote-dev/probe-cmd for one command:
///   state          log every online display (vendor, built-in, mirror, bounds, mode) and TextEdit's windows
///   add W H S      create a stand-in "physical" display (a virtual one the pool treats as physical), like plugging
///                  in a monitor; the reconfiguration callback then mirrors the pool onto it
///   remove         drop the stand-in, like unplugging it
///   textedit       open the TextEdit test window on pool display 0
///   gather         WindowGather.gather(into: [pool display 0])
enum MirrorProbe {
    private static var standIn: VirtualDisplay?
    private static var timer: Timer?
    private static let file = NSHomeDirectory() + "/remote-dev/probe-cmd"

    static func startIfRequested() {
        guard ProcessInfo.processInfo.environment["RHOST_MIRROR_PROBE"] == "1" else { return }
        log("probe: mirror probe on, commands in \(file)")
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            guard let cmd = try? String(contentsOfFile: file, encoding: .utf8) else { return }
            try? FileManager.default.removeItem(atPath: file)
            run(cmd.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init))
        }
    }

    private static func run(_ a: [String]) {
        log("probe: \(a.joined(separator: " "))")
        switch a.first {
        case "state": state()
        case "add":
            let n = a.dropFirst().compactMap { Int($0) }
            let req = DisplayRequest(width: n.first ?? 1440, height: n.dropFirst().first ?? 900, scale: n.dropFirst(2).first ?? 2, refresh: 60)
            standIn = VirtualDisplay(index: 8, req: req, slot: 8)
            if let p = standIn {
                DisplayPool.probeTarget = p.displayID
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { log("probe: stand-in before mirroring:"); state() }
            }
        case "remove": DisplayPool.probeTarget = 0; standIn = nil
        case "textedit": if let vd = DisplayPool.displays.first { TestTextEdit.open(on: vd.bounds) }
        case "gather": if let vd = DisplayPool.displays.first { WindowGather.gather(into: [vd.displayID]) }
        default: log("probe: unknown command")
        }
    }

    static func state() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
        CGGetOnlineDisplayList(32, &ids, &n)
        for d in ids.prefix(Int(n)) {
            let b = CGDisplayBounds(d)
            let m = CGDisplayCopyDisplayMode(d).map { "\($0.width)x\($0.height)pt \($0.pixelWidth)x\($0.pixelHeight)px \($0.refreshRate)Hz" } ?? "no mode"
            log("probe: display \(d) vendor=\(String(CGDisplayVendorNumber(d), radix: 16)) builtin=\(CGDisplayIsBuiltin(d)) main=\(CGDisplayIsMain(d)) "
                + "active=\(CGDisplayIsActive(d)) mirrors=\(CGDisplayMirrorsDisplay(d)) bounds=\(Int(b.minX)),\(Int(b.minY)) \(Int(b.width))x\(Int(b.height)) \(m)")
        }
        log("probe: pool inUse=\(DisplayPool.inUse) physical=\(DisplayPool.physicalDisplay().map(String.init) ?? "none") \(DisplayPool.describe())")
        // Window server view (works while locked, unlike AX): normal-layer windows per display, TextEdit's frames.
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var perDisplay: [CGDirectDisplayID: Int] = [:]
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let bd = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd),
                  r.width > 50, r.height > 50 else { continue }
            let d = ids.prefix(Int(n)).max { CGDisplayBounds($0).intersection(r).width * CGDisplayBounds($0).intersection(r).height
                                            < CGDisplayBounds($1).intersection(r).width * CGDisplayBounds($1).intersection(r).height }
            let onD = d.map { !CGDisplayBounds($0).intersection(r).isNull } ?? false
            perDisplay[onD ? d! : 0, default: 0] += 1
            if (w[kCGWindowOwnerName as String] as? String) == "TextEdit" {
                log("probe: cg TextEdit window \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)) onscreen=\(w[kCGWindowIsOnscreen as String] as? Bool ?? false)")
            }
        }
        log("probe: layer-0 windows per display (0 = none): \(perDisplay.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))")
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit") {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &v)
            for w in (v as? [AXUIElement]) ?? [] {
                var p: CFTypeRef?, s: CFTypeRef?
                AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &p)
                AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s)
                var pt = CGPoint.zero, sz = CGSize.zero
                if let p { AXValueGetValue(p as! AXValue, .cgPoint, &pt) }
                if let s { AXValueGetValue(s as! AXValue, .cgSize, &sz) }
                log("probe: TextEdit window at \(Int(pt.x)),\(Int(pt.y)) \(Int(sz.width))x\(Int(sz.height))")
            }
        }
    }
}
