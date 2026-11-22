import Foundation
import Combine
import Pairing
import Shared

/// One Mac the UI can show: paired, seen on the LAN, seen on the tailnet, or saved but not paired (it must be paired
/// before it can connect).
public struct KnownMac: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable { case paired(PairRecord), nearby, tailnet, savedUnpaired }
    public var id: String                 // deviceID when known, else "ts:<dnsName>" / "bonjour:<name>" / "saved:<uuid>"
    public var name: String
    public var status: Status
    public var addresses: [PeerAddress]   // in dial order
    /// How it was last seen; nil when it isn't seen right now (offline, or never seen).
    public var path: PathKind?
    public var acceptingPairing: Bool
    /// The UI's SavedMac (its UUID string) this Mac maps to, if any.
    public var savedID: String?
    /// The device ID, when a pair record or a Bonjour TXT gave one.
    public var deviceID: String?
    /// The detected kind: the pair record's, else the Bonjour TXT `k`, else unknown (Tailscale peers, saved Macs).
    public var kind: MacKind
    /// Public memberwise init so fakes can build one.
    public init(id: String, name: String, status: Status, addresses: [PeerAddress], path: PathKind? = nil,
                acceptingPairing: Bool = false, savedID: String? = nil, deviceID: String? = nil, kind: MacKind = .unknown) {
        self.id = id; self.name = name; self.status = status; self.addresses = addresses; self.path = path
        self.acceptingPairing = acceptingPairing; self.savedID = savedID; self.deviceID = deviceID; self.kind = kind
    }

    /// The kind whose icon is shown: the user's choice for a paired Mac, else the detected kind.
    public var icon: MacKind { record?.iconOverride ?? kind }

    public var isPaired: Bool { if case .paired = status { return true } else { return false } }
    public var record: PairRecord? { if case let .paired(r) = status { return r } else { return nil } }
    /// Seen right now on the LAN or the tailnet.
    public var online: Bool { path != nil && path != .manual }
}

/// What PeerDirectory needs to know about the UI's saved Macs (rule 3). Discovery can't see `SavedMac`.
public struct SavedMacHint: Equatable, Sendable {
    public var id: String          // SavedMac.id.uuidString
    public var name: String
    public var host: String        // the manual address
    public var port: UInt16
    public var pairID: String?
    public init(id: String, name: String, host: String, port: UInt16 = defaultPort, pairID: String? = nil) {
        self.id = id; self.name = name; self.host = host; self.port = port; self.pairID = pairID
    }
}

/// Merges the pair records, Bonjour, Tailscale and the saved Macs into one list (the rules are on `merge`). Main
/// queue only. `start()` browses Bonjour and polls Tailscale every `tailscaleInterval` seconds; call it while the
/// panel or the window is visible and `stop()` when neither is.
public final class PeerDirectory: ObservableObject {
    @Published public private(set) var macs: [KnownMac] = []
    /// False hides the Tailnet section: no CLI, or Tailscale isn't running.
    @Published public private(set) var tailscaleRunning = false

    public var tailscaleInterval: TimeInterval = 15
    /// This Mac's device ID, so its own advertisement isn't listed.
    public var selfID: String? { didSet { recompute() } }
    public var savedMacs: [SavedMacHint] = [] { didSet { if savedMacs != oldValue { recompute() } } }

    private let store: PairStore
    private let tailscale: TailscaleListing
    private let bonjour: BonjourBrowsing?
    private var records: [PairRecord] = []
    private var services: [BonjourService] = []
    private var peers: [TailscalePeer]?
    private var timer: Timer?
    private var started = false
    private var tsInFlight = false

    public convenience init(store: PairStore, tailscale: TailscaleListing) {
        self.init(store: store, tailscale: tailscale, bonjour: BonjourBrowser(), selfID: nil)
    }

    /// `bonjour: nil` browses nothing (previews, tests).
    public init(store: PairStore, tailscale: TailscaleListing, bonjour: BonjourBrowsing?, selfID: String?) {
        self.store = store; self.tailscale = tailscale; self.bonjour = bonjour; self.selfID = selfID
        bonjour?.onChange = { [weak self] list in self?.services = list; self?.recompute() }
    }

    public func start() {
        guard !started else { refresh(); return }
        started = true
        bonjour?.start()
        timer = Timer.scheduledTimer(withTimeInterval: tailscaleInterval, repeats: true) { [weak self] _ in
            self?.pollTailscale()
        }
        refresh()
    }

    public func stop() {
        started = false
        bonjour?.stop()
        timer?.invalidate(); timer = nil
    }

    /// Re-reads the pair store now and asks Tailscale again (off the main thread).
    public func refresh() {
        records = store.records()
        recompute()
        pollTailscale()
    }

    /// Re-reads the pair store only (call it from the pairs-changed observer).
    public func reloadRecords() {
        records = store.records()
        recompute()
    }

    /// Replaces the discovered inputs synchronously: for previews, screenshots and tests. `tailscale: nil` = not running.
    public func ingest(records: [PairRecord]? = nil, bonjour: [BonjourService], tailscale: [TailscalePeer]?) {
        if let records { self.records = records }
        services = bonjour
        peers = tailscale
        tailscaleRunning = tailscale != nil
        recompute()
    }

    private func pollTailscale() {
        guard tailscale.available else {
            if tailscaleRunning || peers != nil { peers = nil; tailscaleRunning = false; recompute() }
            return
        }
        guard !tsInFlight else { return }
        tsInFlight = true
        let ts = tailscale
        // The CLI runs on a global queue inside peers(); only the result comes back to the main actor.
        Task { @MainActor [weak self] in
            let p = await ts.peers()
            guard let self else { return }
            self.tsInFlight = false
            if p != self.peers || self.tailscaleRunning != (p != nil) {
                self.peers = p
                self.tailscaleRunning = p != nil
                self.recompute()
            }
        }
    }

    private func recompute() {
        let list = Self.merge(records: records, bonjour: services, tailscale: peers, saved: savedMacs, selfID: selfID)
        if list != macs { macs = list }
        learnBonjourAddresses(list)
    }

    /// Rule 1: a paired Mac seen on the LAN gets its bonjour address (`hn.local`) stored, when it changed.
    private func learnBonjourAddresses(_ list: [KnownMac]) {
        for m in list {
            guard let r = m.record, m.path == .lan, let a = m.addresses.first, a.kind == .bonjour,
                  !r.addresses.contains(a) else { continue }
            try? store.update(r.peerDeviceID) { rec in
                rec.addresses.removeAll { $0.kind == .bonjour }
                rec.addresses.insert(a, at: 0)
            }
        }
    }

    // MARK: - The merge (pure)

    static func norm(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespaces).lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        return h
    }

    /// The rules, in order:
    /// 1. Bonjour `id` == record id: paired, on the LAN.
    /// 2. A Tailscale peer whose DNSName or one of its IPs matches a record's tailnet address: paired, on the tailnet.
    /// 3. A saved Mac with no pairID whose host is a Bonjour `hn.local`, a tailnet name or IP: savedUnpaired, linked.
    /// 4. Everything else: Nearby (Bonjour) or Tailnet (Tailscale).
    /// Dial order: a Bonjour address seen in the last 60 s; the tailnet DNSName, then its IPs, if Tailscale runs and the
    /// peer is online; lastAddress; the manual addresses; then any other stored address.
    public static func merge(records: [PairRecord], bonjour: [BonjourService], tailscale: [TailscalePeer]?,
                             saved: [SavedMacHint], selfID: String?, now: Date = Date()) -> [KnownMac] {
        let fresh = bonjour.filter { ($0.present || now.timeIntervalSince($0.lastSeen) < BonjourBrowser.linger)
                                     && $0.txt.deviceID != selfID && !$0.host.isEmpty }
        var bonjourLeft = fresh
        var tsLeft = tailscale ?? []
        var out: [KnownMac] = []

        func tsMatch(_ hosts: Set<String>) -> TailscalePeer? {
            guard let i = tsLeft.firstIndex(where: { p in hosts.contains(norm(p.dnsName)) || p.ips.contains { hosts.contains(norm($0)) } })
            else { return nil }
            return tsLeft.remove(at: i)
        }
        func tsAddresses(_ p: TailscalePeer, port: UInt16) -> [PeerAddress] {
            [PeerAddress(kind: .tailnet, host: p.dnsName, port: port)] + p.ips.map { PeerAddress(kind: .tailnet, host: $0, port: port) }
        }
        func dedup(_ a: [PeerAddress]) -> [PeerAddress] {
            var seen = Set<String>()
            return a.filter { seen.insert("\(norm($0.host)):\($0.port)").inserted }
        }

        // Rules 1 and 2: pair records.
        for r in records {
            let port = r.addresses.first?.port ?? r.lastAddress?.port ?? defaultPort
            var addrs: [PeerAddress] = []
            var path: PathKind?
            var pairing = false
            var seenKind = MacKind.unknown
            // Anyone can advertise any `id`. With several adverts for this record, prefer the one at an address the
            // record already has (else the first); all of them leave the Nearby list.
            let claims = bonjourLeft.filter { $0.txt.deviceID == r.peerDeviceID }
            let known = Set((r.addresses + [r.lastAddress].compactMap { $0 }).filter { $0.kind == .bonjour }.map { norm($0.host) })
            if let s = claims.first(where: { known.contains(norm($0.host)) }) ?? claims.first {
                bonjourLeft.removeAll { $0.txt.deviceID == r.peerDeviceID }
                addrs.append(PeerAddress(kind: .bonjour, host: s.host, port: s.port))
                if s.present { path = .lan }
                pairing = s.txt.pairing
                seenKind = s.txt.kind
            }
            var tsHosts = Set(r.addresses.filter { $0.kind == .tailnet }.map { norm($0.host) })
            if let l = r.lastAddress, l.kind == .tailnet { tsHosts.insert(norm(l.host)) }
            if let p = tsMatch(tsHosts), p.online {
                addrs += tsAddresses(p, port: port)
                if path == nil { path = p.path }
            }
            if let l = r.lastAddress { addrs.append(l) }
            addrs += r.addresses.filter { $0.kind == .manual }
            addrs += r.addresses
            if path == nil, addrs.first?.kind == .manual { path = .manual }
            let savedID = saved.first { $0.pairID == r.peerDeviceID }?.id
            // The record's kind when the peer sent one; an advert only fills in for a record without (shown, not stored).
            let kind = (r.peerKind ?? .unknown) == .unknown && seenKind != .unknown ? seenKind : r.kind
            out.append(KnownMac(id: r.peerDeviceID, name: r.peerName, status: .paired(r), addresses: dedup(addrs),
                                path: path, acceptingPairing: pairing, savedID: savedID, deviceID: r.peerDeviceID,
                                kind: kind))
        }

        // Rule 3: saved Macs that aren't paired (no pairID, or its record is gone).
        let pairedIDs = Set(records.map(\.peerDeviceID))
        for m in saved where m.pairID == nil || !pairedIDs.contains(m.pairID!) {
            let h = norm(m.host)
            var addrs: [PeerAddress] = []
            var path: PathKind?
            var pairing = false
            var deviceID: String?
            var kind = MacKind.unknown
            if !h.isEmpty, let i = bonjourLeft.firstIndex(where: { norm($0.host) == h }) {
                let s = bonjourLeft.remove(at: i)
                addrs.append(PeerAddress(kind: .bonjour, host: s.host, port: s.port))
                if s.present { path = .lan }
                pairing = s.txt.pairing; deviceID = s.txt.deviceID; kind = s.txt.kind
            }
            if !h.isEmpty, let p = tsMatch([h]), p.online {
                addrs += tsAddresses(p, port: m.port)
                if path == nil { path = p.path }
            }
            if !h.isEmpty { addrs.append(PeerAddress(kind: .manual, host: m.host.trimmingCharacters(in: .whitespaces), port: m.port)) }
            if path == nil, !addrs.isEmpty { path = isTailnetAddress(h) ? nil : .manual }
            out.append(KnownMac(id: "saved:\(m.id)", name: m.name, status: .savedUnpaired, addresses: dedup(addrs),
                                path: path, acceptingPairing: pairing, savedID: m.id, deviceID: deviceID, kind: kind))
        }

        // Rule 4: the rest.
        var nearby: [KnownMac] = []
        for s in bonjourLeft {
            var addrs = [PeerAddress(kind: .bonjour, host: s.host, port: s.port)]
            // The same Mac on the tailnet: Tailscale's HostName is usually the LocalHostName.
            if let i = tsLeft.firstIndex(where: { norm($0.hostName) == norm(s.txt.localHostName) && !s.txt.localHostName.isEmpty }) {
                let p = tsLeft.remove(at: i)
                if p.online { addrs += tsAddresses(p, port: s.port) }
            }
            nearby.append(KnownMac(id: s.txt.deviceID.isEmpty ? "bonjour:\(s.serviceName)" : s.txt.deviceID,
                                   name: s.txt.name.isEmpty ? s.serviceName : s.txt.name, status: .nearby,
                                   addresses: addrs, path: s.present ? .lan : nil, acceptingPairing: s.txt.pairing,
                                   deviceID: s.txt.deviceID.isEmpty ? nil : s.txt.deviceID, kind: s.txt.kind))
        }
        let tailnet = tsLeft.map { p in
            KnownMac(id: "ts:\(p.dnsName)", name: p.hostName, status: .tailnet,
                     addresses: tsAddresses(p, port: defaultPort), path: p.online ? p.path : nil)
        }
        let byName: (KnownMac, KnownMac) -> Bool = { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return out.sorted(by: byName) + nearby.sorted(by: byName) + tailnet.sorted(by: byName)
    }
}
