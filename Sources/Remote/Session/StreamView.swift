import AppKit
import AVFoundation
import CoreMedia
import Combine
import Shared
import RemoteUI

/// Shows one remote display and turns local mouse/keyboard into InputEvents.
final class StreamView: NSView {
    let index: Int
    /// One layer per tile (a single aspect-fit layer when the display isn't tiled).
    private(set) var tileLayers: [AVSampleBufferDisplayLayer] = [AVSampleBufferDisplayLayer()]
    private var tileRects: [CGRect] = []
    var displayLayer: AVSampleBufferDisplayLayer { tileLayers[0] }
    /// Set by configureTiles with `--presenter metal` (default); then the AVSampleBufferDisplayLayers are not used.
    /// If Metal can't be set up, the view falls back to AVSampleBufferDisplayLayers.
    private(set) var metal: MetalPresenter?
    private var overlayWatch: AnyCancellable?
    private var overlayHide: DispatchWorkItem?
    private let showLock = NSLock()
    let overlay = OverlayModel()
    private var overlayView: NSView?
    var send: ((InputEvent) -> Void)?
    var videoSize = CGSize(width: 16, height: 9)
    var hideLocalCursor = true
    /// Remote cursor shape, drawn locally by macOS at zero latency (local-cursor mode).
    private(set) var remoteCursor: NSCursor?
    /// When the global event tap is capturing keys, the view must not also forward them.
    var keysHandledElsewhere = false
    var shownFrames = 0
    private var tracking: NSTrackingArea?
    private static let blankCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 1, height: 1))
        return NSCursor(image: img, hotSpot: .zero)
    }()

    init(index: Int, frame: NSRect) {
        self.index = index
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.frame = bounds
        displayLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(displayLayer)
        let ov = PassthroughHostingView(rootView: StreamOverlay(model: overlay))
        ov.frame = bounds
        ov.autoresizingMask = [.width, .height]
        addSubview(ov)
        overlayView = ov
        // Keep the SwiftUI overlay out of the layer tree while it shows nothing, so the video layer is the only
        // thing on screen (needed for direct-to-display in fullscreen). Hide after the fade-out has run.
        overlayWatch = overlay.$locked.combineLatest(overlay.$showStats).receive(on: DispatchQueue.main)
            .sink { [weak self] locked, stats in
                guard let self, let ov = self.overlayView else { return }
                self.overlayHide?.cancel()
                if locked || stats { ov.isHidden = false; return }
                let w = DispatchWorkItem { [weak ov] in ov?.isHidden = true }
                self.overlayHide = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
            }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    private var activeCursor: NSCursor? { hideLocalCursor ? Self.blankCursor : remoteCursor }

    func setRemoteCursor(_ c: NSCursor) {
        remoteCursor = c
        window?.invalidateCursorRects(for: self)
        if let w = window, w.isKeyWindow, bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) {
            activeCursor?.set()
        }
    }

    override func resetCursorRects() {
        if let c = activeCursor { addCursorRect(bounds, cursor: c) }
    }
    override func cursorUpdate(with event: NSEvent) {
        if let c = activeCursor { c.set() } else { super.cursorUpdate(with: event) }
    }

    /// Split the view into per-tile layers (rects in video pixels, origin top-left).
    func configureTiles(_ rects: [CGRect]) {
        if copts.presenter == "metal",
           let m = MetalPresenter(videoSize: videoSize, tiles: rects, displaySync: copts.presentSync, drawables: copts.drawables) {
            tileLayers.forEach { $0.removeFromSuperlayer() }
            metal = m
            layer?.addSublayer(m.layer)
            if let ov = overlayView { ov.removeFromSuperview(); addSubview(ov) }
            layoutTiles()
            return
        }
        guard rects.count > 1 else { return }
        tileLayers.forEach { $0.removeFromSuperlayer() }
        tileLayers = rects.map { _ in
            let l = AVSampleBufferDisplayLayer()
            l.videoGravity = .resize
            return l
        }
        tileRects = rects
        tileLayers.forEach { layer?.addSublayer($0) }
        if let ov = overlayView { ov.removeFromSuperview(); addSubview(ov) }   // keep the overlay on top
        layoutTiles()
    }

    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        layoutTiles()
    }

    private func layoutTiles() {
        if let m = metal {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            m.layer.frame = videoRect
            m.layer.contentsScale = window?.backingScaleFactor ?? 2
            CATransaction.commit()
            return
        }
        guard !tileRects.isEmpty else { return }
        let vr = videoRect, W = videoSize.width, H = videoSize.height
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (l, r) in zip(tileLayers, tileRects) {
            // View/layer origin is bottom-left; tile rects are top-left.
            l.frame = CGRect(x: vr.minX + r.minX / W * vr.width, y: vr.minY + (H - r.maxY) / H * vr.height,
                             width: r.width / W * vr.width, height: r.height / H * vr.height)
        }
        CATransaction.commit()
    }

    /// Show decoded tiles of one group together. Called from decoder threads.
    /// `decodedNs`: when the group finished decoding; `capturedNs`: its capture time on this Mac's clock; `probeSentNs`: send time of a probe click it resolved (or 0).
    func show(_ tiles: [(Int, CVPixelBuffer)], decodedNs: UInt64 = 0, capturedNs: UInt64 = 0, probeSentNs: UInt64 = 0) {
        if let m = metal {
            m.show(tiles, decodedNs: decodedNs, capturedNs: capturedNs, probeSentNs: probeSentNs)
            showLock.lock(); shownFrames += 1; showLock.unlock()
            return
        }
        showLock.lock(); defer { showLock.unlock() }
        for (t, pb) in tiles where t < tileLayers.count { enqueue(pb, on: tileLayers[t]) }
        shownFrames += 1
    }

    private func enqueue(_ pb: CVPixelBuffer, on displayLayer: AVSampleBufferDisplayLayer) {
        var fd: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fd)
        guard let fd else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fd,
                                                 sampleTiming: &timing, sampleBufferOut: &sb)
        guard let sb else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let r = displayLayer.sampleBufferRenderer
        if r.status == .failed { r.flush() }
        r.enqueue(sb)
    }

    /// Rect inside the view where the video is drawn (aspect fit).
    private var videoRect: CGRect {
        let b = bounds
        let s = min(b.width / videoSize.width, b.height / videoSize.height)
        let w = videoSize.width * s, h = videoSize.height * s
        return CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
    }

    private func pos(_ e: NSEvent) -> (Float, Float) {
        let p = convert(e.locationInWindow, from: nil)
        let r = videoRect
        let x = (p.x - r.minX) / r.width
        let y = 1 - (p.y - r.minY) / r.height     // remote origin is top-left
        return (Float(min(max(x, 0), 1)), Float(min(max(y, 0), 1)))
    }

    private func mouseEvent(_ e: NSEvent, kind: InputKind, button: UInt8 = 0, down: Bool = false) {
        var ev = InputEvent(kind: kind)
        ev.display = UInt8(index)
        (ev.x, ev.y) = pos(e)
        ev.button = button; ev.down = down
        ev.clickCount = UInt8(clamping: max(1, kind == .mouseButton ? e.clickCount : 1))
        ev.modifierFlags = UInt64(e.cgEvent?.flags.rawValue ?? 0)
        send?(ev)
    }

    override func mouseMoved(with e: NSEvent) { mouseEvent(e, kind: .mouseMove) }
    override func mouseDragged(with e: NSEvent) { mouseEvent(e, kind: .mouseMove) }
    override func rightMouseDragged(with e: NSEvent) { mouseEvent(e, kind: .mouseMove) }
    override func otherMouseDragged(with e: NSEvent) { mouseEvent(e, kind: .mouseMove) }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); mouseEvent(e, kind: .mouseButton, button: 0, down: true) }
    override func mouseUp(with e: NSEvent) { mouseEvent(e, kind: .mouseButton, button: 0, down: false) }
    override func rightMouseDown(with e: NSEvent) { mouseEvent(e, kind: .mouseButton, button: 1, down: true) }
    override func rightMouseUp(with e: NSEvent) { mouseEvent(e, kind: .mouseButton, button: 1, down: false) }
    override func otherMouseDown(with e: NSEvent) { mouseEvent(e, kind: .mouseButton, button: 2, down: true) }
    override func otherMouseUp(with e: NSEvent) { mouseEvent(e, kind: .mouseButton, button: 2, down: false) }

    override func scrollWheel(with e: NSEvent) {
        var ev = InputEvent(kind: .scroll)
        ev.display = UInt8(index)
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
        ev.scrollX = Float(e.scrollingDeltaX * k)
        ev.scrollY = Float(e.scrollingDeltaY * k)
        ev.modifierFlags = UInt64(e.cgEvent?.flags.rawValue ?? 0)
        send?(ev)
    }

    // Keyboard (windowed mode; capture mode uses the event tap instead)
    private func keyEvent(_ e: NSEvent, down: Bool) {
        guard !keysHandledElsewhere else { return }
        var ev = InputEvent(kind: .key)
        ev.keyCode = e.keyCode; ev.down = down
        ev.modifierFlags = UInt64(e.cgEvent?.flags.rawValue ?? 0)
        send?(ev)
    }
    override func keyDown(with e: NSEvent) { keyEvent(e, down: true) }
    override func keyUp(with e: NSEvent) { keyEvent(e, down: false) }
    override func flagsChanged(with e: NSEvent) {
        guard !keysHandledElsewhere else { return }
        var ev = InputEvent(kind: .flags)
        ev.keyCode = e.keyCode
        ev.modifierFlags = UInt64(e.cgEvent?.flags.rawValue ?? 0)
        send?(ev)
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        // Forward Cmd-combos to the remote, except our own quit (Ctrl+Opt+Shift+Q, as in Moonlight).
        let f = e.modifierFlags.intersection([.control, .option, .command, .shift])
        if f == [.control, .option, .shift] && e.keyCode == 12 { return false }
        if f == [.control, .option, .shift] && e.keyCode == 1 {   // Ctrl+Opt+Shift+S: stats overlay
            if e.type == .keyDown { NotificationCenter.default.post(name: .toggleStats, object: nil) }
            return true
        }
        guard window?.firstResponder === self, e.type == .keyDown else { return false }
        // AppKit usually doesn't deliver keyUp while Cmd is held, so send down+up together.
        keyEvent(e, down: true)
        keyEvent(e, down: false)
        return true
    }
}

extension Notification.Name {
    static let toggleStats = Notification.Name("rremote.toggleStats")
}
