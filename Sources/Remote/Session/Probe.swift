import Foundation
import CoreVideo
import Shared

/// Click-to-pixel latency: click the host test window's probe patch, then time until a decoded frame
/// shows the patch flipped. Covers input send + host injection + app redraw + compositor + capture +
/// encode + network + decode. Excludes this Mac's own display refresh/scan-out.
final class Probe {
    let count: Int
    let display: DisplayRequest
    let send: (InputEvent) -> Void
    private let lock = NSLock()
    private var lastWhite: Bool?
    private var pending: (sentNs: UInt64, wantWhite: Bool)?
    private var results: [Double] = []
    /// metal presenter: click -> the frame showing the flip was on the glass (presentedTime).
    private var glass: [Double] = []
    private var lost = 0
    private var done = 0

    init(count: Int, display: DisplayRequest, send: @escaping (InputEvent) -> Void) {
        self.count = count; self.display = display; self.send = send
    }

    func start() {
        // Park the cursor on the patch, then wait for the first frame to learn the patch state.
        send(mouse(.mouseMove, down: false))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.next() }
    }

    private func mouse(_ kind: InputKind, down: Bool) -> InputEvent {
        var e = InputEvent(kind: kind)
        e.display = 0
        e.x = Float(ProbeGeometry.click.x / CGFloat(display.width))
        e.y = Float(ProbeGeometry.click.y / CGFloat(display.height))
        e.button = 0; e.down = down
        return e
    }

    private func next() {
        lock.lock()
        guard done < count else { lock.unlock(); finish(); return }
        guard let cur = lastWhite else {
            lock.unlock()
            log("probe: no frame of the patch yet (is rhost running with --test-window?)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.next() }
            return
        }
        let id = done
        pending = (nowNs(), !cur)
        lock.unlock()
        send(mouse(.mouseButton, down: true))
        send(mouse(.mouseButton, down: false))
        // Timeout -> lost.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.lock.lock()
            if self.pending != nil && self.done == id { self.pending = nil; self.lost += 1; self.done += 1
                self.lock.unlock(); self.scheduleNext()
            } else { self.lock.unlock() }
        }
    }

    private func scheduleNext() {
        // Random gap so probes don't phase-lock with either side's refresh.
        DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 0.15...0.35)) { self.next() }
    }

    /// Called for every decoded frame of display 0.
    /// `origin`: where this (tile) buffer sits in the display, in pixels.
    /// Returns the send time of the click this frame resolved, or 0.
    @discardableResult
    func onFrame(_ pb: CVPixelBuffer, origin: CGPoint = .zero, scale: Int) -> UInt64 {
        let now = nowNs()
        let x = Int(ProbeGeometry.sample.x) * scale - Int(origin.x), y = Int(ProbeGeometry.sample.y) * scale - Int(origin.y)
        guard x >= 0, y >= 0, x < CVPixelBufferGetWidth(pb), y < CVPixelBufferGetHeight(pb) else { return 0 }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return 0 }
        let luma = base.load(fromByteOffset: y * CVPixelBufferGetBytesPerRowOfPlane(pb, 0) + x, as: UInt8.self)
        let white = luma > 128
        lock.lock()
        lastWhite = white
        var fired: UInt64 = 0
        if let p = pending, p.wantWhite == white {
            results.append(Double(now - p.sentNs) / 1e6)
            pending = nil; done += 1; fired = p.sentNs
        }
        lock.unlock()
        if fired > 0 { scheduleNext() }
        return fired
    }

    /// The frame that resolved the click sent at `sentNs` reached the glass at `presentedNs`.
    func presented(sentNs: UInt64, presentedNs: UInt64) {
        lock.lock(); glass.append(Double(Int64(bitPattern: presentedNs &- sentNs)) / 1e6); lock.unlock()
    }

    private func finish() {
        let s = results.sorted()
        guard !s.isEmpty else { log("probe: no results, lost \(lost)"); exit(1) }
        func pct(_ q: Double) -> Double { s[min(s.count - 1, Int(Double(s.count) * q))] }
        log(String(format: "PROBE click->decoded ms: n=%d lost=%d min %.1f  p10 %.1f  median %.1f  p90 %.1f  p95 %.1f  max %.1f",
                   s.count, lost, s.first!, pct(0.1), pct(0.5), pct(0.9), pct(0.95), s.last!))
        lock.lock(); let gl = glass.sorted(); lock.unlock()
        for (name, g) in [("click->presented (metal presentedTime)", gl)] where !g.isEmpty {
            func gp(_ q: Double) -> Double { g[min(g.count - 1, Int(Double(g.count) * q))] }
            log(String(format: "PROBE %@ ms: n=%d min %.1f  p10 %.1f  median %.1f  p90 %.1f  p95 %.1f  max %.1f",
                       name, g.count, g.first!, gp(0.1), gp(0.5), gp(0.9), gp(0.95), g.last!))
        }
        exit(0)
    }
}
