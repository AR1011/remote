import Foundation
import VideoToolbox
import CoreMedia
import Shared

/// Low-latency hardware encoder for one tile of one display. Emits ready-to-send video messages.
/// Scheduling (one frame in flight, dirty tracking) is TiledEncoder's job.
final class Encoder {
    let index: UInt8
    let tile: UInt8
    let width: Int, height: Int
    let codec: CMVideoCodecType
    private var session: VTCompressionSession?
    private var forceKeyframe = true
    private let lock = NSLock()
    var onPacket: ((Data) -> Void)?
    /// Called after each frame finishes (success or not), on a VideoToolbox thread.
    var onDone: (() -> Void)?
    /// RHOST_TRACE hook: a frame with this capture time finished encoding.
    var onEncoded: ((UInt64) -> Void)?

    // stats
    private(set) var encodedFrames = 0
    private(set) var encodedBytes = 0
    private(set) var encodeNsTotal: UInt64 = 0

    /// `engineSessions`: how many encode sessions share the hardware encoder (tiles x displays); see ExpectedFrameRate.
    init?(index: Int, tile: Int = 0, width: Int, height: Int, codec: String, bitrateMbps: Double, fps: Int = 60,
          engineSessions: Int = 1) {
        self.index = UInt8(index); self.tile = UInt8(tile); self.width = width; self.height = height
        self.codec = codec == "h264" ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC

        // Try low-latency rate control first; fall back if the encoder refuses it.
        var created = false
        // Low-latency RC measured slower on M2 Pro at 4K (~30fps cap); opt in with RHOST_LLRC=1.
        let llModes: [Bool] = ProcessInfo.processInfo.environment["RHOST_LLRC"] != nil ? [true, false] : [false]
        for lowLatency in llModes {
            var spec: [CFString: Any] = [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            ]
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            var s: VTCompressionSession?
            let st = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: self.codec,
                encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            if st == noErr, let s {
                session = s
                if tile == 0 { log("encoder \(index): \(codec) \(width)x\(height) per tile lowLatencyRC=\(lowLatency)") }
                created = true
                break
            } else {
                log("encoder \(index): create failed lowLatency=\(lowLatency) status=\(st)")
            }
        }
        guard created, let s = session else { return nil }

        func set(_ k: CFString, _ v: Any) {
            let st = VTSessionSetProperty(s, key: k, value: v as CFTypeRef)
            if st != noErr { log("encoder \(index): set \(k) failed \(st)") }
        }
        let env = ProcessInfo.processInfo.environment
        // RHOST_REALTIME=0 drops the RealTime hint; RHOST_EXPFPS=N overrides ExpectedFrameRate (0 = unset).
        if env["RHOST_REALTIME"] != "0" { set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!) }
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        // The media engine clocks itself from the declared rate. All tile sessions of all displays run on one
        // engine, back to back, so declare the rate the engine really has to sustain. With plain fps (120) the
        // M2 Pro stepped its clock down after ~10-20s: per-tile encode 8 -> 14 -> 24ms, 64 -> 24fps.
        let expFps = env["RHOST_EXPFPS"].flatMap(Int.init) ?? fps * max(1, engineSessions)
        if expFps > 0 { set(kVTCompressionPropertyKey_ExpectedFrameRate, expFps as CFNumber) }
        set(kVTCompressionPropertyKey_AverageBitRate, Int(bitrateMbps * 1_000_000) as CFNumber)
        // Cap bursts: allow 1.5x average over 1 second.
        let capBytes = bitrateMbps * 1_000_000 / 8 * 1.5
        set(kVTCompressionPropertyKey_DataRateLimits, [capBytes, 1.0] as CFArray)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 3600 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 60 as CFNumber)
        if self.codec == kCMVideoCodecType_HEVC {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        }
        if env["RHOST_SPEED"] != nil {
            set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue!)
        }
        if let md = env["RHOST_MAXDELAY"].flatMap(Int.init) {
            set(kVTCompressionPropertyKey_MaxFrameDelayCount, md as CFNumber)
        }
        if let rb = env["RHOST_REFS"].flatMap(Int.init) {
            set(kVTCompressionPropertyKey_ReferenceBufferCount, rb as CFNumber)
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
        if tile == 0 {
            func get(_ k: CFString) -> String {
                var v: CFTypeRef?
                let st = VTSessionCopyProperty(s, key: k, allocator: nil, valueOut: &v)
                return st == noErr ? "\(v.map { "\($0)" } ?? "nil")" : "err\(st)"
            }
            log("encoder \(index): ExpectedFrameRate=\(expFps) MaxFrameDelayCount=\(get(kVTCompressionPropertyKey_MaxFrameDelayCount)) RealTime=\(get(kVTCompressionPropertyKey_RealTime))")
        }
    }

    deinit {
        if let s = session {
            // Diagnostic for a VideoToolbox crash seen on 2026-11-21: the last reference can be dropped on a
            // capture or VideoToolbox callback queue (inside this session's own output handler) instead of main.
            if !Thread.isMainThread {
                log("encoder \(index)/\(tile): released off main, on \(String(cString: __dispatch_queue_get_label(nil)))")
            }
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
    }

    func requestKeyframe() { lock.lock(); forceKeyframe = true; lock.unlock() }

    func encode(_ pb: CVPixelBuffer, captureNs: UInt64, group: UInt32, groupCount: Int) {
        guard let s = session else { onDone?(); return }
        lock.lock()
        let kf = forceKeyframe; forceKeyframe = false
        lock.unlock()
        let fn = group
        let props: CFDictionary? = kf ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let pts = CMTime(value: CMTimeValue(captureNs / 1000), timescale: 1_000_000)
        let startNs = nowNs()
        defer {
            let call = nowNs() - startNs
            if call > 8_000_000 && fn % 30 == 0 { log(String(format: "encoder %d: EncodeFrame call blocked %.1fms", Int(index), Double(call) / 1e6)) }
        }
        let st = VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                                 frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard let self else { return }
            defer { self.onDone?() }
            guard status == noErr, let sb else {
                if status != noErr { log("encode error \(status)") }
                return
            }
            self.handle(sb, captureNs: captureNs, startNs: startNs, group: fn, groupCount: groupCount)
        }
        if st != noErr { log("EncodeFrame failed \(st)"); onDone?() }
    }

    private func handle(_ sb: CMSampleBuffer, captureNs: UInt64, startNs: UInt64, group: UInt32, groupCount: Int) {
        let encNs = nowNs()
        var isKey = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let a = atts.first, let notSync = a[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        var w = ByteWriter()
        let hdr = VideoHeader(display: index, flags: isKey ? 1 : 0, tile: tile, groupCount: UInt8(clamping: groupCount),
                              captureNs: captureNs, encodedNs: encNs, group: group)
        hdr.write(&w)

        if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
            let sets = parameterSets(fd)
            w.u8(UInt8(sets.count))
            for p in sets { w.u16(UInt16(p.count)); w.bytes(p) }
        }
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        let len = CMBlockBufferGetDataLength(bb)
        var payload = Data(count: len)
        payload.withUnsafeMutableBytes { raw in
            _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: raw.baseAddress!)
        }
        w.bytes(payload)
        lock.lock()
        encodedFrames += 1
        encodedBytes += len
        encodeNsTotal += encNs - startNs
        lock.unlock()
        onPacket?(w.data)
        onEncoded?(captureNs)
    }

    private func parameterSets(_ fd: CMFormatDescription) -> [Data] {
        var count = 0
        var out: [Data] = []
        let isHEVC = codec == kCMVideoCodecType_HEVC
        func get(_ i: Int, _ ptr: UnsafeMutablePointer<UnsafePointer<UInt8>?>, _ size: UnsafeMutablePointer<Int>,
                 _ cnt: UnsafeMutablePointer<Int>?) -> OSStatus {
            isHEVC
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: ptr,
                                                                     parameterSetSizeOut: size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: ptr,
                                                                     parameterSetSizeOut: size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
        }
        var p: UnsafePointer<UInt8>?
        var sz = 0
        guard get(0, &p, &sz, &count) == noErr else { return [] }
        for i in 0..<count {
            if get(i, &p, &sz, nil) == noErr, let p { out.append(Data(bytes: p, count: sz)) }
        }
        return out
    }

    func takeStats() -> (frames: Int, bytes: Int, encNs: UInt64) {
        lock.lock(); defer { lock.unlock() }
        let r = (encodedFrames, encodedBytes, encodeNsTotal)
        encodedFrames = 0; encodedBytes = 0; encodeNsTotal = 0
        return r
    }
}
