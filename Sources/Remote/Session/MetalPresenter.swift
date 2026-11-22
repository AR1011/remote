import AppKit
import Metal
import QuartzCore
import CoreVideo
import Shared

/// `--presenter metal` (the default): draws all tiles of a sync group into one CAMetalLayer drawable and presents it at once,
/// instead of one AVSampleBufferDisplayLayer per tile. The drawable is the remote display's pixel size, so in
/// fullscreen on a matching screen the layer can go direct to display.
///   --present-sync 0|1    CAMetalLayer.displaySyncEnabled (default 0)
///   --drawables 2|3       CAMetalLayer.maximumDrawableCount (default 3)
///   --metal-cs none       leave CAMetalLayer.colorspace unset (no colour matching) instead of sRGB
final class MetalPresenter {
    let layer = CAMetalLayer()
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?
    private let rects: [CGRect]          // tile rects in video pixels, origin top-left
    private let lock = NSLock()
    private var latest: [CVPixelBuffer?]
    private var pendingDecoded: UInt64 = 0, pendingCaptured: UInt64 = 0
    private var pendingProbe: UInt64 = 0
    private var scheduled = false
    private let renderQ = DispatchQueue(label: "present", qos: .userInteractive)
    /// Called on a Core Animation thread when a frame reached the glass: decode-done and capture time of the newest
    /// group in it, presentation time, and the send time of a probe click this frame resolved (0 if none).
    /// All ns on this Mac's clock (CLOCK_UPTIME_RAW = CACurrentMediaTime's base).
    var onPresented: ((_ decodedNs: UInt64, _ capturedNs: UInt64, _ presentedNs: UInt64, _ probeSentNs: UInt64) -> Void)?
    private(set) var presented = 0, dropped = 0
    private var loggedSize = false

    init?(videoSize: CGSize, tiles: [CGRect], displaySync: Bool, drawables: Int) {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else { return nil }
        device = dev; queue = q
        do {
            let lib = try dev.makeLibrary(source: Self.shader, options: nil)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "vs")
            d.fragmentFunction = lib.makeFunction(name: "fs")
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try dev.makeRenderPipelineState(descriptor: d)
        } catch { log("metal presenter: \(error)"); return nil }
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache)
        rects = tiles.isEmpty ? [CGRect(origin: .zero, size: videoSize)] : tiles
        latest = Array(repeating: nil, count: rects.count)
        layer.device = dev
        layer.pixelFormat = .bgra8Unorm
        if copts.metalColorspace != "none" {
            layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)   // rhost captures sRGB, BT.709 video range
        }
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.drawableSize = videoSize
        layer.displaySyncEnabled = displaySync
        layer.maximumDrawableCount = drawables
        layer.allowsNextDrawableTimeout = true
        layer.contentsGravity = .resize
        log("metal presenter: \(Int(videoSize.width))x\(Int(videoSize.height)) tiles=\(rects.count) displaySync=\(displaySync) drawables=\(drawables)")
    }

    /// New decoded tiles of one group (decoder thread). Coalesces: if a present is already queued, it picks these up.
    func show(_ tiles: [(Int, CVPixelBuffer)], decodedNs: UInt64, capturedNs: UInt64, probeSentNs: UInt64) {
        lock.lock()
        for (t, pb) in tiles where t < latest.count { latest[t] = pb }
        pendingDecoded = decodedNs; pendingCaptured = capturedNs
        if probeSentNs > 0 && pendingProbe == 0 { pendingProbe = probeSentNs }
        let go = !scheduled
        scheduled = true
        lock.unlock()
        if go { renderQ.async { self.render() } }
    }

    private func render() {
        // Take the drawable first (this may wait for one to free up), then the newest tiles.
        let drawable = layer.nextDrawable()
        lock.lock()
        let bufs = latest, dec = pendingDecoded, cap = pendingCaptured, probe = pendingProbe
        pendingProbe = 0; scheduled = false
        lock.unlock()
        guard let drawable, let cache, let cmd = queue.makeCommandBuffer() else {
            if drawable == nil { lock.lock(); dropped += 1; lock.unlock() }
            return
        }
        if !loggedSize {
            loggedSize = true
            let f = layer.frame
            log("metal presenter: drawable \(drawable.texture.width)x\(drawable.texture.height), layer \(Int(f.width))x\(Int(f.height))pt")
        }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = bufs.contains(where: { $0 == nil }) ? .clear : .dontCare
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setRenderPipelineState(pipeline)
        var keep: [CVMetalTexture] = []
        for (r, pb) in zip(rects, bufs) {
            guard let pb, let y = texture(cache, pb, plane: 0, .r8Unorm), let c = texture(cache, pb, plane: 1, .rg8Unorm)
            else { continue }
            keep += [y, c]
            enc.setViewport(MTLViewport(originX: r.minX, originY: r.minY, width: r.width, height: r.height, znear: 0, zfar: 1))
            enc.setFragmentTexture(CVMetalTextureGetTexture(y), index: 0)
            enc.setFragmentTexture(CVMetalTextureGetTexture(c), index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
        drawable.addPresentedHandler { [weak self] d in
            guard let self else { return }
            let t = d.presentedTime
            self.lock.lock()
            if t > 0 { self.presented += 1 } else { self.dropped += 1 }
            self.lock.unlock()
            if t > 0 { self.onPresented?(dec, cap, UInt64(t * 1e9), probe) }
        }
        cmd.present(drawable)
        cmd.addCompletedHandler { _ in _ = keep }   // the CVMetalTextures (and their buffers) live until the GPU is done
        cmd.commit()
    }

    private func texture(_ cache: CVMetalTextureCache, _ pb: CVPixelBuffer, plane: Int, _ fmt: MTLPixelFormat) -> CVMetalTexture? {
        var t: CVMetalTexture?
        let st = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, fmt, CVPixelBufferGetWidthOfPlane(pb, plane),
                                                           CVPixelBufferGetHeightOfPlane(pb, plane), plane, &t)
        return st == kCVReturnSuccess ? t : nil
    }

    func takeCounts() -> (presented: Int, dropped: Int) {
        lock.lock(); defer { lock.unlock() }
        let r = (presented, dropped); presented = 0; dropped = 0
        return r
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 pos [[position]]; float2 uv; };
    vertex V vs(uint vid [[vertex_id]]) {
        float2 uv = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 1.0 : 0.0);
        V o; o.pos = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0); o.uv = uv; return o;
    }
    // NV12, BT.709 video range -> R'G'B' (stays in the sRGB transfer the host captured in).
    fragment half4 fs(V in [[stage_in]], texture2d<half> ty [[texture(0)]], texture2d<half> tc [[texture(1)]]) {
        constexpr sampler s(filter::nearest, address::clamp_to_edge);
        constexpr sampler sc(filter::linear, address::clamp_to_edge);
        half y = (ty.sample(s, in.uv).r - half(16.0 / 255.0)) * half(255.0 / 219.0);
        half2 c = (tc.sample(sc, in.uv).rg - half(128.0 / 255.0)) * half(255.0 / 224.0);
        half3 rgb = half3(y + 1.5748h * c.y, y - 0.1873h * c.x - 0.4681h * c.y, y + 1.8556h * c.x);
        return half4(saturate(rgb), 1.0h);
    }
    """
}
