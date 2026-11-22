import AppKit
import ApplicationServices
import Shared

/// Brings windows that sit on screens the client can't see (the built-in with the lid open, a monitor, a kept virtual
/// display not in this session) onto the first streamed display, through the Accessibility API.
enum WindowGather {
    /// The displays of the running session, empty when none runs. For the host menu's "Bring windows here".
    static var sessionDisplays: [CGDirectDisplayID] = []

    /// Moves every standard window of every regular app whose frame is mostly on a display not in `displays` (or on
    /// no display at all) onto `displays[0]`, keeping its size shrunk to fit, successive windows offset a little.
    /// Skips minimized and full-screen windows. Returns the number moved.
    @discardableResult
    static func gather(into displays: [CGDirectDisplayID]) -> Int {
        guard let first = displays.first else { log("gather: no session displays"); return 0 }
        guard AXIsProcessTrusted() else { log("gather: no Accessibility permission, nothing moved"); return 0 }
        let streamed = Set(displays)
        let dest = usableArea(first)
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
        CGGetActiveDisplayList(32, &ids, &n)
        // A display in a mirror set shows its master's windows; only masters hold windows.
        let screens = ids.prefix(Int(n)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .map { ($0, CGDisplayBounds($0)) }
        var moved = 0, checked = 0, apps = 0, failed = 0
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isTerminated {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.3)   // a hung app must not stall the session
            apps += 1
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &v)
            if err != .success && err != .noValue { failed += 1 }
            for w in (v as? [AXUIElement]) ?? [] {
                guard string(w, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String),
                      !bool(w, kAXMinimizedAttribute), !bool(w, "AXFullScreen"),
                      let pos = axPoint(w), let size = axSize(w) else { continue }
                checked += 1
                let frame = CGRect(origin: pos, size: size)
                let best = screens.map { ($0.0, area(frame.intersection($0.1))) }.max { $0.1 < $1.1 }
                if let best, best.1 > 0, streamed.contains(best.0) { continue }
                let off = CGFloat(moved % 10) * 28
                var s = CGSize(width: min(size.width, dest.width - off), height: min(size.height, dest.height - off))
                var p = CGPoint(x: dest.minX + off, y: dest.minY + off)
                let sv = AXValueCreate(.cgSize, &s)!, pv = AXValueCreate(.cgPoint, &p)!
                // Shrink first so the move isn't clamped, move, then size again: some apps limit a window's size to
                // the screen it is on.
                if s != size { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
                let r = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
                if s != size { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
                if r == .success {
                    moved += 1
                    log("gather: \(app.localizedName ?? "pid \(app.processIdentifier)"): \(fmt(frame)) -> \(fmt(CGRect(origin: p, size: s)))")
                } else {
                    log("gather: \(app.localizedName ?? "?"): move failed (\(r.rawValue))")
                }
            }
        }
        log("gather: moved \(moved) of \(checked) window(s) in \(apps) app(s) onto display \(first)"
            + (failed > 0 ? " (\(failed) app(s) didn't answer)" : ""))
        return moved
    }

    /// The display's bounds without the menu bar and Dock, in global top-left coordinates (as AX and CGDisplayBounds).
    private static func usableArea(_ id: CGDirectDisplayID) -> CGRect {
        let b = CGDisplayBounds(id)
        let primaryH = NSScreen.screens.first?.frame.height ?? b.height
        if let s = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }) {
            let v = s.visibleFrame   // Cocoa: bottom-left origin on the primary screen
            let r = CGRect(x: v.minX, y: primaryH - v.maxY, width: v.width, height: v.height)
            if r.width > 100, r.height > 100, b.intersects(r) { return r }
        }
        return CGRect(x: b.minX, y: b.minY + 40, width: b.width, height: b.height - 40)
    }

    private static func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
    private static func fmt(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))" }

    private static func value(_ e: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success ? v : nil
    }
    private static func string(_ e: AXUIElement, _ attr: String) -> String? { value(e, attr) as? String }
    private static func bool(_ e: AXUIElement, _ attr: String) -> Bool { (value(e, attr) as? Bool) ?? false }
    private static func axPoint(_ e: AXUIElement) -> CGPoint? {
        guard let v = value(e, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }
    private static func axSize(_ e: AXUIElement) -> CGSize? {
        guard let v = value(e, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
}
