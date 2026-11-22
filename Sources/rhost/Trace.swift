import Foundation
import CoreGraphics
import Shared

/// `RHOST_TRACE=1`: host-side timeline of each probe click on display 0, all on the host clock.
/// recv (input message) -> inject (CGEvent posted) -> flip (test window toggled the patch) -> sck (first complete
/// capture whose dirty rects hit the patch) -> submit (tile handed to VideoToolbox) -> done (encoded).
/// Also logs, for that capture, SCK's own timestamps relative to arrival (displayTime, sample PTS).
enum Trace {
    static let on = ProcessInfo.processInfo.environment["RHOST_TRACE"] != nil
    private static let lock = NSLock()
    private static var recv: UInt64 = 0, inject: UInt64 = 0, flip: UInt64 = 0
    private static var sck: UInt64 = 0, sckDisplay: Int64 = 0, sckPts: Int64 = 0
    private static var submit: UInt64 = 0, submitCap: UInt64 = 0
    /// Display 0's SCK display ID, and the probe patch in display-0 buffer pixels (origin top-left).
    static var displayID: CGDirectDisplayID = 0
    static var patchPx: CGRect = .zero

    static func received() { guard on else { return }; lock.lock(); recv = nowNs(); inject = 0; flip = 0; sck = 0; submit = 0; lock.unlock() }
    static func injected() { guard on else { return }; lock.lock(); if recv > 0 && inject == 0 { inject = nowNs() }; lock.unlock() }
    static func flipped() { guard on else { return }; lock.lock(); if recv > 0 && flip == 0 { flip = nowNs() }; lock.unlock() }

    /// A complete SCK frame of `display` arrived at `arrival`; `displayNs`/`ptsNs` are SCK's timestamps (host clock).
    static func captured(display: CGDirectDisplayID, arrival: UInt64, displayNs: UInt64, ptsNs: UInt64, dirty: [CGRect]?) {
        guard on, display == displayID else { return }
        lock.lock(); defer { lock.unlock() }
        guard recv > 0, flip > 0, sck == 0 else { return }
        if let d = dirty, !d.isEmpty, !d.contains(where: { $0.intersects(patchPx) }) { return }
        sck = arrival
        sckDisplay = Int64(bitPattern: displayNs &- arrival)
        sckPts = Int64(bitPattern: ptsNs &- arrival)
    }

    /// TiledEncoder of display 0 submitted `rect` from the capture taken at `cap`.
    static func submitted(display: Int, rect: CGRect, cap: UInt64) {
        guard on, display == 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard sck > 0, submit == 0, cap >= sck, rect.intersects(patchPx) else { return }
        submit = nowNs(); submitCap = cap
    }

    /// Display 0 encoder finished the tile `rect` captured at `cap`.
    static func encoded(display: Int, rect: CGRect, cap: UInt64) {
        guard on, display == 0 else { return }
        lock.lock()
        guard submit > 0, cap == submitCap, rect.intersects(patchPx) else { lock.unlock(); return }
        let done = nowNs()
        func ms(_ a: UInt64, _ b: UInt64) -> Double { a > 0 && b > 0 ? Double(Int64(bitPattern: b &- a)) / 1e6 : -1 }
        let line = String(format: "trace: recv->inject %.1f inject->flip %.1f flip->sck %.1f sck->submit %.1f submit->done %.1f | recv->done %.1f | sck displayTime %+.1f pts %+.1f (vs arrival)",
                          ms(recv, inject), ms(inject, flip), ms(flip, sck), ms(sck, submit), ms(submit, done), ms(recv, done),
                          Double(sckDisplay) / 1e6, Double(sckPts) / 1e6)
        recv = 0; inject = 0; flip = 0; submit = 0; sck = 0
        lock.unlock()
        log(line)
    }
}
