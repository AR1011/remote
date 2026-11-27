import Foundation
import Network

// Wire protocol: every message is [u32 BE length of (type+payload)][u8 type][payload].
public enum MsgType: UInt8 {
    case hello = 1          // client -> host: JSON Hello
    case helloAck = 2       // host -> client: JSON HelloAck
    case video = 3          // host -> client: VideoHeader + param sets + AVCC NAL units
    case input = 4          // client -> host: InputEvent
    case keyframeReq = 5    // client -> host: u8 display [, u8 tile]
    case ping = 6           // client -> host: u64 clientNs
    case pong = 7           // host -> client: u64 clientNs, u64 hostNs
    case frameAck = 8       // client -> host: u32 bytes of the video message just received (flow control)
    case cursor = 9         // host -> client: f32 hotX, hotY, width, height (points) + PNG image
    case status = 10        // host -> client: JSON HostStatus, sent on connect and on change
    case filler = 11        // host -> client: throwaway bytes (rhost --test-blast transport test); ignored
    // Pairing (docs/PAIRING.md, "Pairing").
    case pairSetup = 20     // both ways: JSON PairSetupMsg (Sources/Pairing/PairingExchange.swift)
    case unpair = 21        // client -> host: JSON UnpairMsg; host replies unpairAck and closes
    case unpairAck = 22     // host -> client: empty
    case helloReject = 23   // host -> client: JSON HelloRejectMsg, then the host closes
    case pathInfo = 24      // client -> host: JSON PathInfo, every 2 s
    case clipboard = 25     // both ways, only when Hello.clipboard and HelloAck.clipboard are both true: one chunk of a
                            // clipboard transfer (Clipboard.swift). Older peers drop unknown types.
    case end = 26           // host -> client: empty. The host ended the session (the same Mac replaced it, a revoke,
                            // Disconnect on the host); the client closes as on eof. MsgConn.closeGracefully sends it
                            // and waits for that close; an older client drops it and the host closes after 2 s.
}

/// 4: pairing (Hello.deviceID/proof/clientKind, pairSetup, unpair, helloReject, pathInfo). HelloAck.hostKind and
/// Hello.clientKind (which replaced the unused clientModel) are optional: older peers leave them out. So are
/// Hello.clipboard and HelloAck.clipboard (clipboard sync, message 25), which is why the version stayed 4.
public let protocolVersion = 4
public let defaultPort: UInt16 = 7878

public struct DisplayRequest: Codable, Equatable, Sendable {
    public var width: Int        // points
    public var height: Int       // points
    public var scale: Int        // 1 or 2
    public var refresh: Int
    public init(width: Int, height: Int, scale: Int, refresh: Int) {
        self.width = width; self.height = height; self.scale = scale; self.refresh = refresh
    }
}

public struct Hello: Codable {
    public var version: Int
    public var displays: [DisplayRequest]
    public var codec: String          // "hevc" or "h264"
    public var bitrateMbps: Int
    /// Client draws the cursor itself (zero-latency mouse); host leaves it out of the video and sends its shape.
    public var localCursor: Bool
    /// The client's device ID and its hello proof (PairTLS.helloProof). A hello without them is refused.
    public var deviceID: String?
    public var proof: String?
    /// What sort of Mac the client is (its icon on the host); the host stores it as the record's peerKind.
    public var clientKind: MacKind?
    /// The client wants clipboard sync (its "Share clipboard" setting, `--no-clipboard`). Absent means no.
    public var clipboard: Bool?
    public init(version: Int, displays: [DisplayRequest], codec: String, bitrateMbps: Int, localCursor: Bool,
                deviceID: String? = nil, proof: String? = nil, clientKind: MacKind? = nil, clipboard: Bool? = nil) {
        self.version = version; self.displays = displays; self.codec = codec; self.bitrateMbps = bitrateMbps
        self.localCursor = localCursor
        self.deviceID = deviceID; self.proof = proof; self.clientKind = clientKind; self.clipboard = clipboard
    }
}

/// Why the host refused a hello (or an unpair). Sent as `helloReject` {"reason": ...}; the client's MsgConn reports it
/// as CloseReason.rejected.
/// forwardSecrecy: the host requires ECDHE-PSK (0xCCAC) and the session negotiated plain PSK (0xA8), because the client
/// runs with REMOTE_TLS_FS=0. Sent only after the proof checked out.
public enum HelloRejectReason: String, Codable, Sendable { case notAllowed, badProof, busy, version, forwardSecrecy }
public struct HelloRejectMsg: Codable, Sendable {
    public var reason: HelloRejectReason
    public init(reason: HelloRejectReason) { self.reason = reason }
}
/// client -> host `unpair`: the client's device ID and a proof made exactly like the hello proof.
public struct UnpairMsg: Codable, Sendable {
    public var deviceID: String
    public var proof: String
    public init(deviceID: String, proof: String) { self.deviceID = deviceID; self.proof = proof }
}
/// rttMs = min over 10 s.
public struct PathInfo: Codable, Sendable {
    public var rttMs: Double; public var relayed: Bool; public var wan: Bool
    public init(rttMs: Double, relayed: Bool, wan: Bool) { self.rttMs = rttMs; self.relayed = relayed; self.wan = wan }
}

public struct DisplayInfo: Codable {
    public var index: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// The display is split into tileCols x tileRows independently encoded tiles (see tileRects).
    public var tileCols: Int
    public var tileRows: Int
    public init(index: Int, pixelWidth: Int, pixelHeight: Int, tileCols: Int = 1, tileRows: Int = 1) {
        self.index = index; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.tileCols = tileCols; self.tileRows = tileRows
    }
    public var tiles: [CGRect] { tileRects(width: pixelWidth, height: pixelHeight, cols: tileCols, rows: tileRows) }
}

/// Tile rects in pixels, origin top-left, row-major. Even sizes/origins (NV12 chroma); the last column/row
/// takes the remainder.
public func tileRects(width: Int, height: Int, cols: Int, rows: Int) -> [CGRect] {
    let c = max(1, cols), r = max(1, rows)
    let tw = (width / c) & ~1, th = (height / r) & ~1
    var out: [CGRect] = []
    for y in 0..<r {
        for x in 0..<c {
            let w = x == c - 1 ? width - tw * x : tw
            let h = y == r - 1 ? height - th * y : th
            out.append(CGRect(x: tw * x, y: th * y, width: w, height: h))
        }
    }
    return out
}

public struct HelloAck: Codable {
    public var displays: [DisplayInfo]
    public var codec: String
    public var source: String         // "synthetic" | "screen"
    /// What sort of Mac the host is; the client stores it as the record's peerKind.
    public var hostKind: MacKind?
    /// The host agrees to clipboard sync: the hello asked for it and the host's "Share clipboard" is on. Sync runs
    /// only when this and Hello.clipboard are both true. Absent means no.
    public var clipboard: Bool?
    public init(displays: [DisplayInfo], codec: String, source: String, hostKind: MacKind? = nil, clipboard: Bool? = nil) {
        self.displays = displays; self.codec = codec; self.source = source; self.hostKind = hostKind
        self.clipboard = clipboard
    }
}

public struct HostStatus: Codable, Equatable {
    /// Session is at the lock screen: capture shows only the backdrop, but typed keys reach the password field.
    public var locked: Bool
    public init(locked: Bool) { self.locked = locked }
}

/// Header at the start of each video message (one tile of one display).
/// Tiles encoded from the same capture share `group` (per display, increasing) and carry how many tiles that
/// group has, so the client can show them together.
public struct VideoHeader {
    public static let size = 1 + 1 + 1 + 1 + 8 + 8 + 4
    public var display: UInt8
    public var flags: UInt8            // bit0 keyframe (param sets follow)
    public var tile: UInt8
    public var groupCount: UInt8
    public var captureNs: UInt64       // host clock (CLOCK_UPTIME_RAW)
    public var encodedNs: UInt64       // host clock when encoder produced it
    public var group: UInt32
    public init(display: UInt8, flags: UInt8, tile: UInt8 = 0, groupCount: UInt8 = 1, captureNs: UInt64, encodedNs: UInt64,
                group: UInt32) {
        self.display = display; self.flags = flags; self.tile = tile; self.groupCount = groupCount
        self.captureNs = captureNs; self.encodedNs = encodedNs; self.group = group
    }
    public var isKeyframe: Bool { flags & 1 != 0 }
    public func write(_ w: inout ByteWriter) {
        w.u8(display); w.u8(flags); w.u8(tile); w.u8(groupCount); w.u64(captureNs); w.u64(encodedNs); w.u32(group)
    }
    public static func read(_ r: inout ByteReader) -> VideoHeader? {
        guard let d = r.u8(), let f = r.u8(), let t = r.u8(), let gc = r.u8(), let c = r.u64(), let e = r.u64(), let g = r.u32()
        else { return nil }
        return VideoHeader(display: d, flags: f, tile: t, groupCount: gc, captureNs: c, encodedNs: e, group: g)
    }
}

// MARK: Input events

public enum InputKind: UInt8 {
    case mouseMove = 1, mouseButton = 2, scroll = 3, key = 4, flags = 5, releaseAll = 6
}

public struct InputEvent {
    public var kind: InputKind
    public var display: UInt8 = 0
    public var x: Float = 0            // normalised 0..1 within display
    public var y: Float = 0
    public var button: UInt8 = 0       // 0 left, 1 right, 2 other
    public var down: Bool = false
    public var clickCount: UInt8 = 1
    public var scrollX: Float = 0      // pixel deltas
    public var scrollY: Float = 0
    public var keyCode: UInt16 = 0
    public var modifierFlags: UInt64 = 0   // CGEventFlags raw
    public init(kind: InputKind) { self.kind = kind }

    public func encode() -> Data {
        var w = ByteWriter()
        w.u8(kind.rawValue); w.u8(display); w.f32(x); w.f32(y)
        w.u8(button); w.u8(down ? 1 : 0); w.u8(clickCount)
        w.f32(scrollX); w.f32(scrollY); w.u16(keyCode); w.u64(modifierFlags)
        return w.data
    }
    public static func decode(_ d: Data) -> InputEvent? {
        var r = ByteReader(d)
        guard let k = r.u8(), let kind = InputKind(rawValue: k) else { return nil }
        var e = InputEvent(kind: kind)
        guard let disp = r.u8(), let x = r.f32(), let y = r.f32(), let b = r.u8(), let dn = r.u8(),
              let cc = r.u8(), let sx = r.f32(), let sy = r.f32(), let kc = r.u16(), let mf = r.u64()
        else { return nil }
        e.display = disp; e.x = x; e.y = y; e.button = b; e.down = dn != 0; e.clickCount = cc
        e.scrollX = sx; e.scrollY = sy; e.keyCode = kc; e.modifierFlags = mf
        return e
    }
}

// MARK: Byte helpers (big endian)

public struct ByteWriter {
    public var data = Data()
    public init() {}
    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    public mutating func u32(_ v: UInt32) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    public mutating func u64(_ v: UInt64) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    public mutating func f32(_ v: Float) { u32(v.bitPattern) }
    public mutating func bytes(_ d: Data) { data.append(d) }
}

public struct ByteReader {
    let d: Data
    public var pos: Int
    public init(_ d: Data) { self.d = d; self.pos = d.startIndex }
    public var remaining: Int { d.endIndex - pos }
    public mutating func u8() -> UInt8? { guard remaining >= 1 else { return nil }; defer { pos += 1 }; return d[pos] }
    mutating func uint<T: FixedWidthInteger>(_: T.Type) -> T? {
        let n = MemoryLayout<T>.size
        guard remaining >= n else { return nil }
        var v: T = 0
        for i in 0..<n { v = (v << 8) | T(d[pos + i]) }
        pos += n
        return v
    }
    public mutating func u16() -> UInt16? { uint(UInt16.self) }
    public mutating func u32() -> UInt32? { uint(UInt32.self) }
    public mutating func u64() -> UInt64? { uint(UInt64.self) }
    public mutating func f32() -> Float? { u32().map { Float(bitPattern: $0) } }
    public mutating func bytes(_ n: Int) -> Data? {
        guard remaining >= n else { return nil }
        defer { pos += n }
        return d.subdata(in: pos..<(pos + n))
    }
    public mutating func rest() -> Data { defer { pos = d.endIndex }; return d.subdata(in: pos..<d.endIndex) }
}

public func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

public func log(_ s: String) {
    let ts = String(format: "%.3f", Double(nowNs()) / 1e9)
    FileHandle.standardError.write("[\(ts)] \(s)\n".data(using: .utf8)!)
}
