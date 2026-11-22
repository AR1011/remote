import AppKit
import ApplicationServices
import Shared

/// Opens a TextEdit document and moves its window onto a virtual display (via Accessibility),
/// so tests can exercise a real app: activation on click, I-beam cursor, typing.
enum TestTextEdit {
    static var window: AXUIElement?

    /// Close the test document window (unmodified, so no save prompt).
    static func close() {
        guard let w = window else { return }
        var btn: CFTypeRef?
        if AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &btn) == .success, let b = btn {
            AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
            log("textedit: closed test window")
        }
        window = nil
    }

    static func open(on bounds: CGRect) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "rhost-test.txt")
        try? "rhost TextEdit test\n".write(to: url, atomically: true, encoding: .utf8)
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: cfg) { running, err in
            if let err { log("textedit: open failed \(err)"); return }
            guard let pid = running?.processIdentifier else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { place(pid: pid, bounds: bounds) }
        }
    }

    static func place(pid: pid_t, bounds: CGRect) {
        let ax = AXUIElementCreateApplication(pid)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement], let w = wins.first else { log("textedit: no AX window"); return }
        let r = ProbeGeometry.textEdit
        var pos = CGPoint(x: bounds.minX + r.minX, y: bounds.minY + r.minY)
        var size = CGSize(width: r.width, height: r.height)
        let pv = AXValueCreate(.cgPoint, &pos)!, sv = AXValueCreate(.cgSize, &size)!
        let a = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        let b = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
        window = w
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        log("textedit: placed window at \(pos) size \(size) (ax \(a.rawValue)/\(b.rawValue))")
    }
}
