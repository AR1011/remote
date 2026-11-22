import Foundation
import CoreVideo
import Shared

/// Encodes one display as a grid of independent tiles, and only the tiles that changed.
///
/// - Dirty state is kept per tile *since that tile was last sent*, not per capture: a tile that changed while its
///   encoder was busy (or while the network was backed up) stays dirty and is sent from the latest frame as soon
///   as its encoder frees up, even if no new capture arrives.
/// - Each tile has at most one frame in the encoder (more only adds queueing latency).
/// - Tiles submitted together form a group; the client shows a group at once so seams don't tear.
final class TiledEncoder {
    let display: Int
    let rects: [CGRect]
    let encoders: [Encoder]
    /// Network backpressure check; when false nothing is submitted and dirty tiles wait.
    var canSend: () -> Bool = { true }

    private let lock = NSLock()
    private var dirty: [Bool]
    private var busy: [Bool]
    private var last: CVPixelBuffer?
    private var lastCap: UInt64 = 0
    private var group: UInt32 = 0
    private var pools: [CVPixelBufferPool?]
    private let whole: Bool
    static let async = ProcessInfo.processInfo.environment["RHOST_TILE_ASYNC"] != nil

    // stats (under lock)
    private var groups = 0, tilesSent = 0, refused = 0, captures = 0

    /// `displays`: how many displays are encoded at once (they share the hardware encoder).
    init?(display: Int, width: Int, height: Int, cols: Int, rows: Int, codec: String, bitrateMbps: Int, fps: Int,
          displays: Int = 1) {
        self.display = display
        rects = tileRects(width: width, height: height, cols: cols, rows: rows)
        whole = rects.count == 1
        // Per-tile budget: with every tile changing, the display may use up to 2x its nominal bitrate
        // (the ack window still caps what is actually in flight).
        let n = Double(rects.count)
        let perTile = whole ? Double(bitrateMbps) : Double(bitrateMbps) * 2 / n
        var encs: [Encoder] = []
        for (t, r) in rects.enumerated() {
            guard let e = Encoder(index: display, tile: t, width: Int(r.width), height: Int(r.height), codec: codec,
                                  bitrateMbps: perTile, fps: fps, engineSessions: rects.count * max(1, displays)) else { return nil }
            encs.append(e)
        }
        encoders = encs
        dirty = Array(repeating: true, count: rects.count)
        busy = Array(repeating: false, count: rects.count)
        let rs = rects
        pools = rs.map { r in
            guard rs.count > 1 else { return nil }
            var pool: CVPixelBufferPool?
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: Int(r.width), kCVPixelBufferHeightKey: Int(r.height),
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            return pool
        }
        for (t, e) in encoders.enumerated() {
            if Trace.on { let r = rects[t]; e.onEncoded = { cap in Trace.encoded(display: display, rect: r, cap: cap) } }
            e.onDone = { [weak self] in
                guard let self else { return }
                self.lock.lock(); self.busy[t] = false; self.lock.unlock()
                self.pump()
            }
        }
        log("display \(display): \(cols)x\(rows) tiles of \(Int(rects[0].width))x\(Int(rects[0].height)), \(String(format: "%.1f", perTile)) Mbps each")
    }

    var onPacket: ((Data) -> Void)? {
        didSet { encoders.forEach { $0.onPacket = onPacket } }
    }

    /// New capture. `dirtyRects` in pixels, origin top-left; nil = everything may have changed.
    func submit(_ pb: CVPixelBuffer, captureNs: UInt64, dirtyRects: [CGRect]?) {
        lock.lock()
        last = pb; lastCap = captureNs; captures += 1
        if let rs = dirtyRects, !rs.isEmpty {   // an empty list on a complete frame: don't trust it, resend all
            for r in rs {
                let rr = r.insetBy(dx: -2, dy: -2)   // round outward past chroma / filtering edges
                for (t, tr) in rects.enumerated() where !dirty[t] && tr.intersects(rr) { dirty[t] = true }
            }
        } else {
            for t in dirty.indices { dirty[t] = true }
        }
        lock.unlock()
        pump()
    }

    func requestKeyframe(tile: Int? = nil) {
        lock.lock()
        for t in rects.indices where tile == nil || tile == t {
            encoders[t].requestKeyframe()
            dirty[t] = true
        }
        lock.unlock()
        pump()
    }

    /// Send every dirty tile whose encoder is free. Safe to call from any thread.
    func pump() {
        lock.lock()
        guard let pb = last, dirty.contains(true) else { lock.unlock(); return }
        // Sync mode (default): start a new group only when the previous one is fully encoded, so every changed
        // tile of a capture goes out together and the client can show them as one frame. Async sends each tile
        // as soon as its own encoder is free (more throughput, but tiles of one capture land in different groups).
        if !Self.async && busy.contains(true) { lock.unlock(); return }
        let ready = rects.indices.filter { dirty[$0] && !busy[$0] }
        guard !ready.isEmpty else { lock.unlock(); return }
        guard canSend() else { refused += 1; lock.unlock(); return }
        for t in ready { dirty[t] = false; busy[t] = true }
        if Trace.on { for t in ready { Trace.submitted(display: display, rect: rects[t], cap: lastCap) } }
        group &+= 1
        let g = group, cap = lastCap
        groups += 1; tilesSent += ready.count
        lock.unlock()

        if whole {
            encoders[0].encode(pb, captureNs: cap, group: g, groupCount: 1)
            return
        }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        var crops: [(Int, CVPixelBuffer?)] = []
        for t in ready { crops.append((t, crop(pb, t))) }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        for (t, tb) in crops {
            if let tb {
                encoders[t].encode(tb, captureNs: cap, group: g, groupCount: ready.count)
            } else {
                lock.lock(); busy[t] = false; dirty[t] = true; lock.unlock()
            }
        }
    }

    /// Copy one tile out of an NV12 frame (caller holds the source's base-address lock).
    private func crop(_ src: CVPixelBuffer, _ t: Int) -> CVPixelBuffer? {
        guard let pool = pools[t] else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let dst = out else { return nil }
        let r = rects[t]
        let x = Int(r.minX), y = Int(r.minY), w = Int(r.width), h = Int(r.height)
        guard x + w <= CVPixelBufferGetWidth(src), y + h <= CVPixelBufferGetHeight(src) else { return nil }
        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        for plane in 0..<2 {
            guard let sb = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                  let db = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { return nil }
            let sbpr = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let dbpr = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
            // Plane 0: 1 byte/pixel; plane 1: interleaved CbCr at half height, 2 bytes per 2 pixels.
            let rows = plane == 0 ? h : h / 2
            let y0 = plane == 0 ? y : y / 2
            for row in 0..<rows {
                memcpy(db + row * dbpr, sb + (y0 + row) * sbpr + x, w)
            }
        }
        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    struct Snapshot { var groups, tiles, refused, captures, frames, bytes: Int; var avgEncMs: Double }

    func takeStats() -> Snapshot {
        var frames = 0, bytes = 0, encNs: UInt64 = 0
        for e in encoders { let s = e.takeStats(); frames += s.frames; bytes += s.bytes; encNs += s.encNs }
        lock.lock(); defer { lock.unlock() }
        let s = Snapshot(groups: groups, tiles: tilesSent, refused: refused, captures: captures, frames: frames, bytes: bytes,
                         avgEncMs: frames > 0 ? Double(encNs) / Double(frames) / 1e6 : 0)
        groups = 0; tilesSent = 0; refused = 0; captures = 0
        return s
    }
}
