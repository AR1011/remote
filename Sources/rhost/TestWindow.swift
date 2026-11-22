import AppKit
import QuartzCore
import Shared

var signalSources: [DispatchSourceSignal] = []

/// Borderless windows can't become key by default; this one can, so it receives typed keys.
final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Logs input that reaches the test window, to verify injection end to end.
final class InputLogView: NSView {
    var onMouseDown: ((NSPoint) -> Void)?
    var quiet = false
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func p(_ e: NSEvent) -> String { let l = e.locationInWindow; return String(format: "(%.0f,%.0f)", l.x, l.y) }
    override func mouseDown(with e: NSEvent) {
        onMouseDown?(e.locationInWindow)
        // Behave like a regular app: a click activates it (accessory apps don't by default).
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil) }
        if !quiet { log("testwin: mouseDown \(p(e)) clicks=\(e.clickCount)") }
        window?.makeFirstResponder(self)
    }
    override func mouseUp(with e: NSEvent) { if !quiet { log("testwin: mouseUp \(p(e))") } }
    override func rightMouseDown(with e: NSEvent) { log("testwin: rightMouseDown \(p(e))") }
    override func mouseDragged(with e: NSEvent) { log("testwin: mouseDragged \(p(e))") }
    override func scrollWheel(with e: NSEvent) { log(String(format: "testwin: scroll dx=%.1f dy=%.1f", e.scrollingDeltaX, e.scrollingDeltaY)) }
    override func keyDown(with e: NSEvent) { log("testwin: keyDown code=\(e.keyCode) chars=\(e.characters ?? "") mods=\(e.modifierFlags.rawValue & 0xffff0000)") }
    override func keyUp(with e: NSEvent) { log("testwin: keyUp code=\(e.keyCode)") }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        log("testwin: keyEquivalent code=\(e.keyCode) chars=\(e.charactersIgnoringModifiers ?? "") cmd=\(e.modifierFlags.contains(.command))")
        return true
    }
}

/// Animated window filling a virtual display, so ScreenCaptureKit always has fresh frames to deliver.
final class TestWindow {
    let window: NSWindow
    private var timer: Timer?
    private let label = NSTextField(labelWithString: "")
    private let box = NSView()
    private var n = 0
    /// Latency probe target: clicking inside it flips it black <-> white. Geometry (points, from the
    /// display's top-left) is shared with the client in Shared/Probe.swift.
    private let patch = NSView()
    private var patchWhite = false
    private var lastTickLog: UInt64 = 0

    private var noiseLayer: CALayer?
    private var noiseBytes = [UInt8](repeating: 0, count: 480 * 270 * 4)

    /// Random 480x270 image scaled up: worst-case content for the encoder.
    private func nextNoise() -> CGImage? {
        for i in stride(from: 0, to: noiseBytes.count, by: 4) {
            let v = UInt32.random(in: 0...UInt32.max)
            noiseBytes[i] = UInt8(v & 0xff); noiseBytes[i + 1] = UInt8((v >> 8) & 0xff)
            noiseBytes[i + 2] = UInt8((v >> 16) & 0xff); noiseBytes[i + 3] = 255
        }
        let provider = CGDataProvider(data: Data(noiseBytes) as CFData)!
        return CGImage(width: 480, height: 270, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 480 * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    init(displayID: CGDirectDisplayID, noise: Bool = false, hz: Int = 60) {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        log("test window for display \(displayID): screen \(screen != nil ? "found" : "NOT FOUND") frame \(frame)")
        window = KeyableWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        window.setFrame(frame, display: true)
        window.backgroundColor = NSColor(calibratedRed: 0.1, green: 0.15, blue: 0.22, alpha: 1)
        window.level = .normal
        window.isReleasedWhenClosed = false
        let content = InputLogView(frame: NSRect(origin: .zero, size: frame.size))
        window.contentView = content
        label.font = .monospacedSystemFont(ofSize: 48, weight: .bold)
        label.textColor = .white
        label.frame = NSRect(x: 40, y: frame.height - 120, width: frame.width - 80, height: 70)
        content.addSubview(label)
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.systemOrange.cgColor
        box.frame = NSRect(x: 0, y: frame.height / 2 - 60, width: 120, height: 120)
        content.addSubview(box)
        patch.wantsLayer = true
        patch.layer?.backgroundColor = NSColor.black.cgColor
        let pr = ProbeGeometry.patch
        patch.frame = NSRect(x: pr.minX, y: frame.height - pr.maxY, width: pr.width, height: pr.height)
        content.addSubview(patch)
        let tf = NSTextField(string: "type here")
        tf.font = .systemFont(ofSize: 32)
        let tr = ProbeGeometry.textField
        tf.frame = NSRect(x: tr.minX, y: frame.height - tr.maxY, width: tr.width, height: tr.height)
        content.addSubview(tf)
        content.onMouseDown = { [weak self] p in
            guard let self, self.patch.frame.contains(p) else { return }
            Trace.flipped()
            self.patchWhite.toggle()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.patch.layer?.backgroundColor = (self.patchWhite ? NSColor.white : NSColor.black).cgColor
            CATransaction.commit()
        }
        if noise {
            content.wantsLayer = true
            let l = CALayer()
            l.frame = content.bounds
            l.magnificationFilter = .nearest
            l.zPosition = -1
            content.layer?.addSublayer(l)
            noiseLayer = l
        }
        window.orderFrontRegardless()
        let w = frame.width
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / Double(max(30, hz)), repeats: true) { [weak self] _ in
            guard let self else { return }
            self.n += 1
            if self.n % 600 == 0 {
                let t = nowNs()
                if self.lastTickLog > 0 { log(String(format: "testwin: %.1f ticks/s", 600 / (Double(t - self.lastTickLog) / 1e9))) }
                self.lastTickLog = t
            }
            let p = CGFloat(self.n % 120) / 120
            self.box.frame.origin.x = p * (w - 120)
            if let l = self.noiseLayer {
                CATransaction.begin(); CATransaction.setDisableActions(true)
                l.contents = self.nextNoise()
                CATransaction.commit()
            }
            self.label.stringValue = String(format: "rhost test window  display %u  frame %d", displayID, self.n)
        }
    }

    func close() { timer?.invalidate(); window.close() }
}
