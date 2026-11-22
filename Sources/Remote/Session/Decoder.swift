import Foundation
import VideoToolbox
import CoreMedia
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Shared

/// Hardware decoder for one tile of one remote display. Produces CVPixelBuffers.
final class Decoder {
    let index: Int
    let tile: Int
    let codec: String
    private var fd: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var paramSets: [Data] = []
    var onImage: ((CVPixelBuffer, VideoHeader, UInt64) -> Void)?   // header, client recv ns
    var needKeyframe: (() -> Void)?
    private var waitingForKey = true

    init(index: Int, tile: Int = 0, codec: String) { self.index = index; self.tile = tile; self.codec = codec }

    deinit { if let s = session { VTDecompressionSessionInvalidate(s) } }

    func handle(_ msg: Data, recvNs: UInt64) {
        var r = ByteReader(msg)
        guard let hdr = VideoHeader.read(&r) else { return }
        if hdr.isKeyframe {
            guard let n = r.u8() else { return }
            var sets: [Data] = []
            for _ in 0..<n {
                guard let l = r.u16(), let p = r.bytes(Int(l)) else { return }
                sets.append(p)
            }
            if sets != paramSets { paramSets = sets; rebuild() }
            waitingForKey = false
        } else if waitingForKey || session == nil {
            needKeyframe?()
            return
        }
        let nal = r.rest()
        decode(nal, hdr: hdr, recvNs: recvNs)
    }

    private func rebuild() {
        if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
        fd = nil
        let ptrs = paramSets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { ptrs.forEach { $0.deallocate() } }
        let cptrs = ptrs.map { UnsafePointer($0) }
        let sizes = paramSets.map { $0.count }
        var newFd: CMFormatDescription?
        let st: OSStatus = cptrs.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { sp in
                codec == "h264"
                    ? CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: pp.count,
                        parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!, nalUnitHeaderLength: 4,
                        formatDescriptionOut: &newFd)
                    : CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: pp.count,
                        parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!, nalUnitHeaderLength: 4,
                        extensions: nil, formatDescriptionOut: &newFd)
            }
        }
        guard st == noErr, let newFd else { log("decoder \(index): format desc failed \(st)"); return }
        fd = newFd
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
        var s: VTDecompressionSession?
        let st2 = VTDecompressionSessionCreate(allocator: nil, formatDescription: newFd,
                                               decoderSpecification: spec as CFDictionary,
                                               imageBufferAttributes: attrs as CFDictionary,
                                               outputCallback: nil, decompressionSessionOut: &s)
        guard st2 == noErr, let s else { log("decoder \(index): session failed \(st2)"); return }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
        let dim = CMVideoFormatDescriptionGetDimensions(newFd)
        log("decoder \(index): \(codec) \(dim.width)x\(dim.height)")
    }

    private func decode(_ nal: Data, hdr: VideoHeader, recvNs: UInt64) {
        guard let s = session, let fd else { return }
        var bb: CMBlockBuffer?
        let len = nal.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: len, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: len, flags: 0,
                                                 blockBufferOut: &bb) == noErr, let bb else { return }
        nal.withUnsafeBytes { raw in
            _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: len)
        }
        var sb: CMSampleBuffer?
        var size = len
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fd, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return }
        let st = VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { [weak self] status, _, img, _, _ in
            guard let self else { return }
            if status != noErr {
                log("decoder \(self.index): decode error \(status)")
                self.waitingForKey = true
                self.needKeyframe?()
                return
            }
            if let img { self.onImage?(img, hdr, recvNs) }
        }
        if st != noErr {
            log("decoder \(index): decode submit error \(st)")
            waitingForKey = true
            needKeyframe?()
        }
    }
}

func writePNG(_ pb: CVPixelBuffer, to path: String) -> Bool {
    let ci = CIImage(cvPixelBuffer: pb)
    let ctx = CIContext()
    guard let cg = ctx.createCGImage(ci, from: ci.extent),
          let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(dst, cg, nil)
    return CGImageDestinationFinalize(dst)
}

/// Collects the decoded tiles of one capture group so they are shown together (no tearing across seams).
/// Tiles of a group arrive from separate decoders in any order; per tile, order is preserved.
final class TileAssembler {
    private let lock = NSLock()
    private var pending: [UInt32: (count: Int, items: [(Int, CVPixelBuffer, VideoHeader)])] = [:]
    private var lastShown: UInt32 = 0

    /// Returns the tiles to show now (oldest group first), or [] to wait for the rest of the group.
    func add(tile: Int, _ pb: CVPixelBuffer, _ hdr: VideoHeader) -> [(Int, CVPixelBuffer, VideoHeader)] {
        lock.lock(); defer { lock.unlock() }
        let g = hdr.group
        if g <= lastShown { return [(tile, pb, hdr)] }   // straggler of a group already flushed
        var e = pending[g] ?? (max(1, Int(hdr.groupCount)), [])
        e.items.append((tile, pb, hdr))
        guard e.items.count >= e.count else { pending[g] = e; return [] }
        pending[g] = nil
        // Flush any older incomplete groups first (a tile was lost or is late): never hold stale tiles back.
        var out: [(Int, CVPixelBuffer, VideoHeader)] = []
        for k in pending.keys.sorted() where k < g { out += pending[k]!.items; pending[k] = nil }
        lastShown = g
        return out + e.items
    }
}
