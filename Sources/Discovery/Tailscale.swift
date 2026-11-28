import Foundation
import Security
import Pairing
import Shared

/// How a session reaches a Mac. `tailnetUnknown`: on the tailnet, but there is no live WireGuard path to judge yet.
public enum PathKind: String, Codable, Sendable { case lan, tailnetDirect, tailnetRelayed, tailnetUnknown, manual }

public struct TailscalePeer: Equatable, Sendable {
    public var hostName: String; public var dnsName: String; public var ips: [String]
    public var online: Bool; public var path: PathKind
    /// Public memberwise init so fakes can build one.
    public init(hostName: String, dnsName: String, ips: [String], online: Bool, path: PathKind) {
        self.hostName = hostName; self.dnsName = dnsName; self.ips = ips; self.online = online; self.path = path
    }
}

/// peers() returns nil when Tailscale is not running.
public protocol TailscaleListing: AnyObject {
    func peers() async -> [TailscalePeer]?
    var available: Bool { get }
    /// This Mac's own tailnet addresses; empty when Tailscale isn't running.
    func selfAddresses(port: UInt16) async -> [PeerAddress]
}
public extension TailscaleListing {
    func selfAddresses(port: UInt16) async -> [PeerAddress] { [] }
}

/// Tailnet peers from the Tailscale CLI (`status --json`). Degrades silently: no CLI → `available == false`; not
/// running, a timeout or bad JSON → `peers() == nil`. Each call runs the CLI off the main thread with a 3 s limit.
public final class TailscaleCLI: TailscaleListing {
    public static let candidatePaths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                                        "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
    public let path: String?
    public let timeout: TimeInterval

    public init(timeout: TimeInterval = 3) {
        self.timeout = timeout
        path = Self.findCLI()
    }

    public var available: Bool { path != nil }

    /// The app bundle, then Homebrew and /usr/local. `$TAILSCALE_CLI` names another path in dev-tools builds; in
    /// release builds it can only turn the CLI off (a path that isn't executable, e.g. /nonexistent).
    public static func findCLI(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let fm = FileManager.default
        if let p = env["TAILSCALE_CLI"], !p.isEmpty {
            guard fm.isExecutableFile(atPath: p) else { return nil }
            #if REMOTE_DEV_TOOLS
            return p
            #endif
        }
        return candidatePaths.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Whether `path` may be run. The CLI runs as this user from the helper, which holds Screen Recording and
    /// Accessibility, so a binary another account could plant is refused:
    /// - the app bundle's CLI must be signed by Tailscale (Developer ID or App Store, team W5364U7YZB);
    /// - any other path (Homebrew, /usr/local, after symlinks) must be owned by root or this user, and neither it
    ///   nor its directory (nor the symlink's directory) writable by group or others.
    /// Checked once per path, on first use (the signature check takes ~0.2 s), off the main thread.
    static func trusted(_ path: String) -> Bool {
        trustLock.lock(); defer { trustLock.unlock() }
        if let v = trustCache[path] { return v }
        let v = checkTrust(path)
        if !v { log("tailscale: not running \(path): its signature or ownership isn't trusted") }
        trustCache[path] = v
        return v
    }
    private static let trustLock = NSLock()
    nonisolated(unsafe) private static var trustCache: [String: Bool] = [:]

    private static func checkTrust(_ path: String) -> Bool {
        #if REMOTE_DEV_TOOLS
        if let p = ProcessInfo.processInfo.environment["TAILSCALE_CLI"], p == path { return true }   // tests' fake CLI
        #endif
        if path.hasPrefix("/Applications/Tailscale.app/") {
            var code: SecStaticCode?
            var req: SecRequirement?
            guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: "/Applications/Tailscale.app") as CFURL, [], &code) == errSecSuccess,
                  let code,
                  SecRequirementCreateWithString("anchor apple generic and certificate leaf[subject.OU] = \"W5364U7YZB\"" as CFString,
                                                 [], &req) == errSecSuccess
            else { return false }
            return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), req) == errSecSuccess
        }
        let fm = FileManager.default
        let real = (try? fm.destinationOfSymbolicLink(atPath: path)).map {
            URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: path).deletingLastPathComponent()).standardizedFileURL.path
        } ?? path
        func safe(_ p: String) -> Bool {
            var st = stat()
            guard stat(p, &st) == 0 else { return false }
            return (st.st_uid == 0 || st.st_uid == getuid()) && st.st_mode & (S_IWGRP | S_IWOTH) == 0
        }
        return [path, real].allSatisfy { safe((($0 as NSString).deletingLastPathComponent)) } && safe(real)
    }

    public func peers() async -> [TailscalePeer]? {
        guard let path else { return nil }
        let timeout = self.timeout
        return await withCheckedContinuation { (c: CheckedContinuation<[TailscalePeer]?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                c.resume(returning: Self.run(path, timeout: timeout).flatMap(Self.parse))
            }
        }
    }

    /// Runs `<cli> status --json`, reading stdout to the end before waiting, and kills it after `timeout`.
    static func run(_ path: String, timeout: TimeInterval) -> Data? {
        guard trusted(path) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["status", "--json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return p.terminationReason == .exit && p.terminationStatus == 0 ? data : nil
    }

    /// This Mac's own tailnet addresses (MagicDNS name first, then its IPs), for the host's pairing reply (P6).
    /// Empty when Tailscale isn't installed or running.
    public func selfAddresses(port: UInt16) async -> [PeerAddress] {
        guard let path else { return [] }
        let timeout = self.timeout
        return await withCheckedContinuation { (c: CheckedContinuation<[PeerAddress], Never>) in
            DispatchQueue.global(qos: .utility).async {
                c.resume(returning: Self.run(path, timeout: timeout).map { Self.parseSelf($0, port: port) } ?? [])
            }
        }
    }

    /// The `Self` node of `status --json` as tailnet addresses; empty unless `BackendState == "Running"`.
    public static func parseSelf(_ json: Data, port: UInt16) -> [PeerAddress] {
        guard let st = try? JSONDecoder().decode(Status.self, from: json), st.BackendState == "Running", let me = st.Self
        else { return [] }
        var hosts: [String] = []
        if let dns = me.DNSName, !dns.isEmpty { hosts.append(dns.hasSuffix(".") ? String(dns.dropLast()) : dns) }
        hosts += me.TailscaleIPs ?? []
        return hosts.map { PeerAddress(kind: .tailnet, host: $0, port: port) }
    }

    private struct Status: Decodable {
        var BackendState: String?
        var `Self`: Node?
        var Peer: [String: Node]?
        struct Node: Decodable {
            var HostName: String?
            var DNSName: String?
            var OS: String?
            var TailscaleIPs: [String]?
            var Online: Bool?
            var Active: Bool?
            var Relay: String?
            var CurAddr: String?
            var PeerRelay: String?
        }
    }

    /// The macOS peers in `status --json`, or nil unless `BackendState == "Running"`. `Self` is never a peer.
    public static func parse(_ json: Data) -> [TailscalePeer]? {
        guard let st = try? JSONDecoder().decode(Status.self, from: json), st.BackendState == "Running" else { return nil }
        return (st.Peer ?? [:]).values.compactMap { n -> TailscalePeer? in
            guard n.OS == "macOS", let dns = n.DNSName, !dns.isEmpty else { return nil }
            let name = dns.hasSuffix(".") ? String(dns.dropLast()) : dns
            return TailscalePeer(hostName: n.HostName ?? name, dnsName: name, ips: n.TailscaleIPs ?? [],
                                 online: n.Online ?? false,
                                 path: path(active: n.Active ?? false, curAddr: n.CurAddr ?? "", relay: n.Relay ?? "",
                                            peerRelay: n.PeerRelay ?? ""))
        }
        .sorted { $0.hostName.localizedStandardCompare($1.hostName) == .orderedAscending }
    }

    /// `Relay` is the home DERP region, not "relayed". relayed = Active && CurAddr == "" && (Relay || PeerRelay).
    /// A peer that isn't Active has no path to judge: unknown until connected, never "relayed".
    public static func path(active: Bool, curAddr: String, relay: String, peerRelay: String) -> PathKind {
        guard active else { return .tailnetUnknown }
        if !curAddr.isEmpty { return .tailnetDirect }
        return !relay.isEmpty || !peerRelay.isEmpty ? .tailnetRelayed : .tailnetUnknown
    }
}

/// True for an address in Tailscale's CGNAT range 100.64.0.0/10, or its IPv6 ULA prefix fd7a:115c:a1e0::/48.
public func isTailnetAddress(_ host: String) -> Bool {
    let h = host.lowercased()
    if h.hasSuffix(".ts.net") { return true }
    if h.hasPrefix("fd7a:115c:a1e0:") { return true }
    let parts = h.split(separator: ".").compactMap { Int($0) }
    guard parts.count == 4, h.split(separator: ".").count == 4 else { return false }
    return parts[0] == 100 && (64...127).contains(parts[1])
}
