import Foundation
import Shared
import Pairing

// The types the UI, the session and the hosting helper share. HostService (the UI's
// side) is in HostService.swift, the XPC plumbing in HostXPC.swift.

public enum HostPermission: String, Codable, Sendable { case screenRecording, accessibility }

public struct HostSessionInfo: Codable, Equatable, Sendable {
    public var peerDeviceID: String
    public var peerName: String
    public var address: String
    public var displays: [DisplayRequest]
    public var codec: String
    public var bitrateMbps: Int
    public var since: Date
    public var rttMs: Double?
    /// The client's detected kind (its hello, else its record). The UI applies the record's iconOverride itself.
    public var peerKind: MacKind?
    // A public memberwise init, so the helper and the UI's fakes can build one.
    public init(peerDeviceID: String, peerName: String, address: String, displays: [DisplayRequest], codec: String,
                bitrateMbps: Int, since: Date, rttMs: Double? = nil, peerKind: MacKind? = nil) {
        self.peerDeviceID = peerDeviceID; self.peerName = peerName; self.address = address; self.displays = displays
        self.codec = codec; self.bitrateMbps = bitrateMbps; self.since = since; self.rttMs = rttMs; self.peerKind = peerKind
    }
}

public struct HostStatusSnapshot: Codable, Equatable, Sendable {
    public var listening: Bool
    public var port: UInt16
    public var screenRecording: Bool
    public var accessibility: Bool
    public var virtualDisplays: Int
    public var session: HostSessionInfo?
    public var pairing: PairingWindowInfo?
    public var lastEvent: String?        // "Wrong code from 192.168.1.20", "Unpaired by Studio"
    /// The running helper's "version (build)" from its Info.plist; nil before 1.0.2 and outside a bundle. The UI
    /// restarts a helper whose build isn't the one in its own bundle (Remote.app replaced while hosting).
    public var helperBuild: String?
    // A public memberwise init, so the helper and the UI's fakes can build one.
    public init(listening: Bool, port: UInt16, screenRecording: Bool, accessibility: Bool, virtualDisplays: Int,
                session: HostSessionInfo? = nil, pairing: PairingWindowInfo? = nil,
                lastEvent: String? = nil, helperBuild: String? = nil) {
        self.listening = listening; self.port = port; self.screenRecording = screenRecording
        self.accessibility = accessibility; self.virtualDisplays = virtualDisplays; self.session = session
        self.pairing = pairing; self.lastEvent = lastEvent; self.helperBuild = helperBuild
    }
}

public enum HostingState: Equatable, Sendable {
    case off, requiresApproval, starting, on(HostStatusSnapshot), devAgent(HostStatusSnapshot?), failed(String)
}

/// The UI side. The UI uses only this protocol, so it can fake it.
public protocol HostServiceControlling: AnyObject {
    var state: HostingState { get }
    var onChange: ((HostingState) -> Void)? { get set }         // main queue
    func setHostingEnabled(_ on: Bool) throws                   // SMAppService register/unregister
    func openPairing() async throws -> PairingWindowInfo
    func closePairing()
    func disconnectSession()
    func bringWindowsHere()
    func requestPermission(_ p: HostPermission) async -> Bool
}

/// The XPC wire protocol (the helper exports it; HostService wraps it). JSON Data payloads.
@objc public protocol HostServiceXPC {
    func snapshot(_ reply: @escaping (Data) -> Void)
    func subscribe(_ listener: HostStatusListenerXPC)
    func openPairing(_ reply: @escaping (Data?, String?) -> Void)
    func closePairing()
    func disconnectSession()
    func bringWindowsHere()
    func requestPermission(_ name: String, reply: @escaping (Bool) -> Void)
}
@objc public protocol HostStatusListenerXPC { func statusChanged(_ snapshot: Data) }
public let hostServiceMachName = "dev.remote.host.xpc"

/// Exit codes of a `Remote --host …` session; the launcher maps them to messages.
public enum SessionExit: Int32, Sendable {
    case ok = 0, unpaired = 20, badKey = 21, notAllowed = 22, busy = 23, unreachable = 24, version = 26, forwardSecrecy = 27
}

// MARK: - Shared by the helper, the session and the launcher

public extension SessionExit {
    /// The session's exit for a `helloReject` from the host.
    init(_ reject: HelloRejectReason) {
        switch reject {
        case .notAllowed: self = .notAllowed
        case .busy: self = .busy
        case .version: self = .version
        case .forwardSecrecy: self = .forwardSecrecy
        case .badProof: self = .badKey
        }
    }

    /// One user-facing sentence for a failed session, nil for `.ok`. `name` is the host Mac's name.
    func message(name: String) -> String? {
        switch self {
        case .ok: return nil
        case .unpaired: return "\(name) no longer knows this Mac. Unpair it here and pair again."
        case .badKey: return "The pairing with \(name) is broken. Unpair it here and on \(name), then pair again."
        case .notAllowed: return "\(name) doesn’t allow this Mac to control it. Turn on “Can control this Mac” for this Mac on \(name)."
        case .busy: return "\(name) is busy with another session. Try again in a moment."
        case .unreachable: return "Couldn’t reach \(name). Is it on, and is hosting turned on?"
        case .version: return "\(name) runs a different version of Remote. Update Remote on both Macs."
        case .forwardSecrecy:
            return "\(name) requires forward secrecy, and this Mac has it turned off (REMOTE_TLS_FS=0). Remove that setting here, or set REMOTE_TLS_FS=0 on \(name) too."
        }
    }
}

/// Files shared by the UI and the helper. The same rule as `RemotePaths.stateDir` (Pairing): `$REMOTE_STATE_DIR`, else
/// ~/Library/Application Support/Remote. Kept here so that the helper's lock and the UI's IPC work
/// without the Pairing target.
public enum HostPaths {
    public static var stateDir: URL {
        if let d = ProcessInfo.processInfo.environment["REMOTE_STATE_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Remote")
    }
    /// Creates the state directory (0700) if needed and returns the path of `name` in it.
    public static func file(_ name: String) -> URL {
        let d = stateDir
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return d.appendingPathComponent(name)
    }
    /// The dev LaunchAgent (scripts/deploy-host.sh). While it exists the UI doesn't register the SMAppService job.
    public static var devAgentPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/dev.remote.rhost.plist")
    }
    public static let devAgentLabel = "dev.remote.rhost"
    public static let agentLabel = "dev.remote.host"
    public static let agentPlistName = "dev.remote.host.plist"
}

/// This Mac's "Share clipboard" setting (Settings › This Mac), on by default. One setting for both roles: as a client
/// it decides Hello.clipboard (the launcher passes `--no-clipboard` when it is off), as a host HelloAck.clipboard.
/// Kept in settings.json in the state directory, which the UI and the helper share as they share the pair store, so
/// the helper reads it at each hello: no XPC, and it works under `rhost --foreground` and while the UI is closed.
/// Turning it off applies to new sessions. It fails closed: no settings.json means on, but one that can't be read or
/// decoded means off.
public enum ClipboardSetting {
    struct File: Codable { var shareClipboard: Bool? }
    static var url: URL { HostPaths.file("settings.json") }

    public static var enabled: Bool { read(at: url) }

    /// Saves the setting; throws when it couldn't be written (the UI then shows what is in effect).
    public static func setEnabled(_ on: Bool) throws { try write(on, at: url) }

    private static let badFileLogged = OnceFlag()

    public static func read(at u: URL) -> Bool {
        do {
            return try JSONDecoder().decode(File.self, from: Data(contentsOf: u)).shareClipboard ?? true
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            return true
        } catch {
            if badFileLogged.first() { log("clipboard: \(u.lastPathComponent) can't be read or decoded, so Share clipboard is off") }
            return false
        }
    }

    /// Keeps the file's other keys when it decodes; a file that doesn't is replaced.
    public static func write(_ on: Bool, at u: URL) throws {
        var f = (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(File.self, from: $0) } ?? File()
        f.shareClipboard = on
        try JSONEncoder().encode(f).write(to: u, options: .atomic)
    }
}

/// True the first time `first()` is called, then false (any thread).
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.lock(); defer { lock.unlock() }; let f = !done; done = true; return f }
}

/// The path report a session writes to its log every 2 s on a non-LAN path (once on a LAN), for the UI: the RTT
/// badge, "Slow path (RTT 140 ms)" and "Relayed via DERP". One line: `session-path: {"rttMs":…,"relayed":…,"wan":…}`.
public enum SessionPathReport {
    public static let prefix = "session-path: "
    public static func line(_ p: PathInfo) -> String {
        prefix + (String(data: (try? JSONEncoder().encode(p)) ?? Data(), encoding: .utf8) ?? "{}")
    }
    /// The PathInfo in a log line, wherever the prefix is (log lines start with a timestamp).
    public static func parse<S: StringProtocol>(_ line: S) -> PathInfo? {
        guard let r = line.range(of: prefix) else { return nil }
        return try? JSONDecoder().decode(PathInfo.self, from: Data(line[r.upperBound...].utf8))
    }
}

/// The design's "slow path" rule: the RTT stays above 40 ms for 5 s on a tailnet address.
public struct SlowPathDetector: Sendable {
    public var thresholdMs: Double
    public var hold: TimeInterval
    private var above: Date?
    public init(thresholdMs: Double = 40, hold: TimeInterval = 5) { self.thresholdMs = thresholdMs; self.hold = hold }
    /// Feed each sample; returns whether the path counts as slow now.
    public mutating func add(rttMs: Double, wan: Bool, at t: Date = Date()) -> Bool {
        guard wan, rttMs > thresholdMs else { above = nil; return false }
        if above == nil { above = t }
        return t.timeIntervalSince(above!) >= hold
    }
}
