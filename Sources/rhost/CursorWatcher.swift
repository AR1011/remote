import AppKit
import Shared

/// Watches the system cursor shape and reports changes, so the client can draw the cursor locally.
final class CursorWatcher {
    private var timer: Timer?
    private var lastKey: Int?
    var onChange: ((Data) -> Void)?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.poll() }
        poll()
    }
    func stop() { timer?.invalidate(); timer = nil }
    func resend() { lastKey = nil; poll() }

    private var n = 0
    private func poll() {
        n += 1
        if ProcessInfo.processInfo.environment["RHOST_CURSOR_DEBUG"] != nil && n % 30 == 0 {
            let sys = NSCursor.currentSystem
            log("cursordbg: active=\(NSApp.isActive) key=\(NSApp.keyWindow != nil) current=\(NSCursor.current == NSCursor.iBeam ? "ibeam" : NSCursor.current == NSCursor.arrow ? "arrow" : "other") sys=\(sys.map { "\($0.image.size) hot \($0.hotSpot)" } ?? "nil") mouse=\(NSEvent.mouseLocation)")
        }
        let c = NSCursor.currentSystem ?? NSCursor.arrow
        let img = c.image
        guard let tiff = img.tiffRepresentation else { return }
        var h = Hasher(); h.combine(tiff); h.combine(c.hotSpot.x); h.combine(c.hotSpot.y)
        let key = h.finalize()
        guard key != lastKey else { return }
        lastKey = key
        // Largest representation, for crisp HiDPI cursors.
        let reps = img.representations.compactMap { $0 as? NSBitmapImageRep }
        guard let rep = reps.max(by: { $0.pixelsWide < $1.pixelsWide }) ?? NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        var w = ByteWriter()
        w.f32(Float(c.hotSpot.x)); w.f32(Float(c.hotSpot.y))
        w.f32(Float(img.size.width)); w.f32(Float(img.size.height))
        w.bytes(png)
        log("cursor shape changed: \(Int(img.size.width))x\(Int(img.size.height))pt hot \(c.hotSpot) png \(png.count)B")
        onChange?(w.data)
    }
}
