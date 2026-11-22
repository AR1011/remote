import Foundation
import CoreGraphics
import CoreVideo
import CoreText
import ScreenCaptureKit
import VideoToolbox
import Shared

protocol FrameSource: AnyObject {
    var onFrame: ((CVPixelBuffer, UInt64, [CGRect]?) -> Void)? { get set }
    func start()
    func stop()
    /// Re-deliver the most recent frame (used for keyframe requests on static screens).
    func redeliverLast()
}

// MARK: Synthetic test pattern (no permissions needed)

final class SyntheticSource: FrameSource {
    var onFrame: ((CVPixelBuffer, UInt64, [CGRect]?) -> Void)?
    let width: Int, height: Int, index: Int
    private var pool: CVPixelBufferPool?
    private var yuvPool: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private let yuv = ProcessInfo.processInfo.environment["RHOST_SYNTH_BGRA"] == nil
    private var timer: DispatchSourceTimer?
    private let fps: Int
    private var n = 0
    private var last: CVPixelBuffer?
    private let q = DispatchQueue(label: "synthetic", qos: .userInteractive)
    private var background: Data?
    private(set) var drawNs: UInt64 = 0

    private func renderBackground(bytesPerRow: Int) -> Data {
        var d = Data(count: bytesPerRow * height)
        d.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            let hue = CGFloat(index) * 0.35
            ctx.setFillColor(CGColor(red: 0.08 + hue * 0.2, green: 0.10, blue: 0.16, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setStrokeColor(CGColor(gray: 0.3, alpha: 1)); ctx.setLineWidth(1)
            for x in stride(from: 0, to: width, by: 120) { ctx.stroke(CGRect(x: x, y: 0, width: 0, height: height)) }
            for y in stride(from: 0, to: height, by: 120) { ctx.stroke(CGRect(x: 0, y: y, width: width, height: 0)) }
        }
        return d
    }

    init(index: Int, width: Int, height: Int, fps: Int = 60) {
        self.index = index; self.width = width; self.height = height; self.fps = fps
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        // Encoder input in the same format SCK delivers (NV12 video range), converted on the GPU.
        var yattrs = attrs
        yattrs[kCVPixelBufferPixelFormatTypeKey] = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        CVPixelBufferPoolCreate(nil, nil, yattrs as CFDictionary, &yuvPool)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
    }

    func start() {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: q)
        t.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / max(1, fps)), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }
    func stop() { timer?.cancel(); timer = nil }
    func redeliverLast() { q.async { if let l = self.last { self.onFrame?(l, nowNs(), nil) } } }

    private func tick() {
        guard let pool else { return }
        var pbo: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbo)
        guard let pb = pbo else { return }
        let cap = nowNs()
        CVPixelBufferLockBaseAddress(pb, [])
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        // Background (fill + grid) is rendered once and copied in.
        if background == nil { background = renderBackground(bytesPerRow: CVPixelBufferGetBytesPerRow(pb)) }
        background!.withUnsafeBytes { src in
            memcpy(CVPixelBufferGetBaseAddress(pb)!, src.baseAddress!, src.count)
        }
        // moving block, one full sweep every 2s
        let phase = CGFloat(n % 120) / 120
        ctx.setFillColor(CGColor(red: 1, green: 0.6, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: phase * CGFloat(width - 200), y: CGFloat(height) / 2 - 100, width: 200, height: 200))
        // text
        let text = "display \(index)  frame \(n)  \(width)x\(height)" as CFString
        let font = CTFontCreateWithName("Menlo" as CFString, CGFloat(height) / 18, nil)
        let attr = CFAttributedStringCreate(nil, text, [kCTFontAttributeName: font,
                                                        kCTForegroundColorAttributeName: CGColor(gray: 1, alpha: 1)] as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textPosition = CGPoint(x: 60, y: CGFloat(height) - CGFloat(height) / 10)
        CTLineDraw(line, ctx)
        CVPixelBufferUnlockBaseAddress(pb, [])
        drawNs = nowNs() - cap
        if n % 120 == 0 { log(String(format: "synthetic %d: draw %.2fms", index, Double(drawNs) / 1e6)) }
        n += 1
        var out = pb
        if yuv, let yuvPool, let transfer {
            var yo: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, yuvPool, &yo)
            if let yo, VTPixelTransferSessionTransferImage(transfer, from: pb, to: yo) == noErr { out = yo }
        }
        drawNs = nowNs() - cap
        last = out
        onFrame?(out, cap, nil)
    }
}

// MARK: ScreenCaptureKit source (needs Screen Recording permission)

final class ScreenSource: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate {
    var onFrame: ((CVPixelBuffer, UInt64, [CGRect]?) -> Void)?
    let displayID: CGDirectDisplayID
    let width: Int, height: Int
    let showsCursor: Bool
    let fps: Int
    private var stream: SCStream?
    private let q = DispatchQueue(label: "sck", qos: .userInteractive)
    private var last: CVPixelBuffer?
    private(set) var completeFrames = 0
    private(set) var idleFrames = 0
    /// RHOST_DIRTY_DEBUG=N logs dirty rects of every Nth complete frame.
    static let dirtyEvery = Int(ProcessInfo.processInfo.environment["RHOST_DIRTY_DEBUG"] ?? "") ?? 0
    static var dirtyDebug: Bool { dirtyEvery > 0 }

    init(displayID: CGDirectDisplayID, width: Int, height: Int, showsCursor: Bool, fps: Int) {
        self.displayID = displayID; self.width = width; self.height = height; self.showsCursor = showsCursor
        self.fps = fps
    }

    func start() {
        Task { await self.startAsync() }
    }

    private func startAsync() async {
        // The virtual display can take a moment to show up in shareable content.
        for attempt in 0..<20 {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let d = content.displays.first(where: { $0.displayID == displayID }) {
                    try await startStream(d)
                    return
                }
                log("sck: display \(displayID) not in shareable content yet (attempt \(attempt)); have \(content.displays.map(\.displayID))")
            } catch {
                log("sck: shareable content error: \(error)")
                if (error as NSError).code == -3801 { log("sck: Screen Recording permission denied"); return }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        log("sck: gave up finding display \(displayID)")
    }

    private func startStream(_ d: SCDisplay) async throws {
        let filter = SCContentFilter(display: d, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.colorSpaceName = CGColorSpace.sRGB
        let env = ProcessInfo.processInfo.environment
        // RHOST_SCK_FPS: ask SCK for a different max rate than the display refresh (0 = no limit).
        let sckFps = env["RHOST_SCK_FPS"].flatMap(Int.init) ?? fps
        cfg.minimumFrameInterval = sckFps > 0 ? CMTime(value: 1, timescale: CMTimeScale(sckFps)) : .zero
        cfg.queueDepth = env["RHOST_SCK_QDEPTH"].flatMap(Int.init) ?? 5
        cfg.showsCursor = showsCursor
        cfg.capturesAudio = false
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
        log("sck: capturing display \(displayID) at \(width)x\(height) max \(sckFps)fps queueDepth \(cfg.queueDepth)")
    }

    func stop() {
        let s = stream; stream = nil
        Task { try? await s?.stopCapture() }
    }

    func redeliverLast() { q.async { if let l = self.last { self.onFrame?(l, nowNs(), nil) } } }
    func resetCounts() { completeFrames = 0; idleFrames = 0 }
    private let lagLock = NSLock()
    private var lags: [Double] = []
    /// RHOST_TRACE: median arrival - sample PTS (ms) since the last call.
    func takeLagMedian() -> Double? {
        lagLock.lock(); defer { lags = []; lagLock.unlock() }
        guard !lags.isEmpty else { return nil }
        return lags.sorted()[lags.count / 2]
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = atts.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { return }
        guard status == .complete, let pb = CMSampleBufferGetImageBuffer(sb) else { idleFrames += 1; return }
        completeFrames += 1
        if Self.dirtyDebug && completeFrames % Self.dirtyEvery == 0 {
            let rects = (info[.dirtyRects] as? [NSDictionary] ?? []).compactMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            let cr = (info[.contentRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            log("sck dirty d\(displayID): n=\(rects.count) \(rects.prefix(6).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }) content=\(cr.map { "\($0)" } ?? "-") scale=\(info[.scaleFactor] ?? "-") contentScale=\(info[.contentScale] ?? "-") buf=\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))")
        }
        let cap = nowNs()
        // .displayTime is the frame's display deadline (~12ms ahead of now on macOS 27), not a capture
        // time, so latency is measured from arrival here.
        last = pb
        // Changed regions since the previous capture, in buffer pixels, origin top-left (verified on macOS 27).
        let dirty = (info[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        if Trace.on {
            let disp = (info[.displayTime] as? UInt64).map(machToNs) ?? 0
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            let ptsNs = pts.isValid ? UInt64(max(0, pts.seconds) * 1e9) : 0
            Trace.captured(display: displayID, arrival: cap, displayNs: disp, ptsNs: ptsNs, dirty: dirty)
            if ptsNs > 0 { lagLock.lock(); lags.append(Double(Int64(bitPattern: cap &- ptsNs)) / 1e6); lagLock.unlock() }
        }
        onFrame?(pb, cap, dirty)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("sck: stream stopped: \(error)")
    }
}

private let timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
func machToNs(_ t: UInt64) -> UInt64 { t * UInt64(timebase.numer) / UInt64(timebase.denom) }
