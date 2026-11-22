import CryptoKit
import Foundation
import Discovery
import HostServiceAPI
import Pairing
import Shared

// Fakes for the pairing layer and the hosting helper, so the whole UI runs (and renders) without the helper, a pair
// store or the network.
// Turned on with REMOTE_FAKE_SERVICES=1 (see RemoteServices.fromEnvironment), and used by render-screenshots.
// All names and addresses here are made up.
//
// Interactive knobs (debug builds): REMOTE_FAKE_PAIRING=ok|wrong|expire|none decides what the fake host's pairing window does after
// it opens (default ok: a peer enters the code after 4 s and pairs after 6 s). On the typing side, FakePairingClient
// accepts 482913; 000000 is a wrong code, 111111 busy, 222222 unreachable, 333333 not pairing, 444444 version,
// 555555 times out.

public enum FakeData {
    public static let me = DeviceIdentity(deviceID: "00000000-0000-4000-8000-000000000001", name: "MacBook Pro",
                                          model: "Mac15,7", localHostName: "MacBook-Pro", kind: .laptop)
    static let day: TimeInterval = 86_400
    public static let studio = PairRecord(peerDeviceID: "5C1E0000-0000-4000-8000-0000000000A1", peerName: "Studio Mac",
                                          peerModel: "Mac14,13", pairedAt: Date().addingTimeInterval(-40 * day),
                                          peerMayControlMe: false, peerAllowsMe: true,
                                          addresses: [PeerAddress(kind: .bonjour, host: "Studio-Mac.local"),
                                                      PeerAddress(kind: .tailnet, host: "studio-mac.example-tail.ts.net")],
                                          lastConnected: Date().addingTimeInterval(-3_600),
                                          lastAddress: PeerAddress(kind: .bonjour, host: "Studio-Mac.local"), peerKind: .studio)
    public static let mini = PairRecord(peerDeviceID: "5C1E0000-0000-4000-8000-0000000000A2", peerName: "Mac mini",
                                        peerModel: "Mac16,10", pairedAt: Date().addingTimeInterval(-9 * day),
                                        peerMayControlMe: true, peerAllowsMe: true,
                                        addresses: [PeerAddress(kind: .tailnet, host: "mac-mini.example-tail.ts.net"),
                                                    PeerAddress(kind: .tailnet, host: "100.88.12.40")],
                                        lastConnected: Date().addingTimeInterval(-2 * day), peerKind: .mini)
    public static let air = PairRecord(peerDeviceID: "5C1E0000-0000-4000-8000-0000000000A3", peerName: "MacBook Air",
                                       peerModel: "Mac15,12", pairedAt: Date().addingTimeInterval(-2 * day),
                                       peerMayControlMe: true, peerAllowsMe: false,
                                       addresses: [PeerAddress(kind: .manual, host: "192.168.1.21")], peerKind: .laptop)
    public static var records: [PairRecord] { [studio, mini, air] }

    static func txt(_ id: String, _ name: String, _ hn: String, model: String, kind: MacKind,
                    pairing: Bool = false) -> DiscoveryTXT {
        DiscoveryTXT(deviceID: id, name: name, localHostName: hn, model: model, accepting: true, pairing: pairing,
                     protocolVersion: 4, kind: kind)
    }
    public static var bonjour: [BonjourService] {
        [BonjourService(serviceName: "Studio Mac", txt: txt(studio.peerDeviceID, "Studio Mac", "Studio-Mac", model: "Mac14,13",
                                                            kind: .studio),
                        host: "Studio-Mac.local", port: defaultPort),
         BonjourService(serviceName: "Ana's MacBook Air", txt: txt("5C1E0000-0000-4000-8000-0000000000B1", "Ana's MacBook Air",
                                                                   "Anas-MacBook-Air", model: "Mac15,12", kind: .laptop,
                                                                   pairing: true),
                        host: "Anas-MacBook-Air.local", port: defaultPort),
         BonjourService(serviceName: "Office iMac", txt: txt("5C1E0000-0000-4000-8000-0000000000B2", "Office iMac", "Office-iMac",
                                                             model: "Mac16,2", kind: .imac),
                        host: "Office-iMac.local", port: defaultPort)]
    }
    public static let tailnet: [TailscalePeer] = [
        TailscalePeer(hostName: "mac-mini", dnsName: "mac-mini.example-tail.ts.net", ips: ["100.88.12.40"], online: true,
                      path: .tailnetRelayed),
        TailscalePeer(hostName: "travel-mbp", dnsName: "travel-mbp.example-tail.ts.net", ips: ["100.71.3.9"], online: true,
                      path: .tailnetDirect),
        TailscalePeer(hostName: "home-imac", dnsName: "home-imac.example-tail.ts.net", ips: ["100.90.4.17"], online: false,
                      path: .tailnetUnknown),
    ]

    public static func hostSession(since: Date = Date().addingTimeInterval(-754), rttMs: Double? = 3.1) -> HostSessionInfo {
        HostSessionInfo(peerDeviceID: air.peerDeviceID, peerName: "MacBook Air", address: "192.168.1.21",
                        displays: [DisplayRequest(width: 1920, height: 1080, scale: 2, refresh: 120),
                                   DisplayRequest(width: 1920, height: 1080, scale: 2, refresh: 120)],
                        codec: "hevc", bitrateMbps: 150, since: since, rttMs: rttMs, peerKind: .laptop)
    }
    public static func snapshot(session: HostSessionInfo? = nil, pairing: PairingWindowInfo? = nil,
                                screenRecording: Bool = true, accessibility: Bool = true) -> HostStatusSnapshot {
        HostStatusSnapshot(listening: true, port: defaultPort, screenRecording: screenRecording, accessibility: accessibility,
                           virtualDisplays: 2, session: session, pairing: pairing)
    }
}

/// In-memory pair store. `changed` fires on the main queue after every write, like the real store's pairs-changed
/// notification.
public final class FakePairStore: PairStore, @unchecked Sendable {
    private let lock = NSLock()
    private var recs: [PairRecord]
    private var keys: [String: SymmetricKey] = [:]
    var changed: (() -> Void)?

    public init(records: [PairRecord] = FakeData.records) {
        recs = records
        for r in records { keys[r.peerDeviceID] = SymmetricKey(size: .bits256) }
    }
    public func records() -> [PairRecord] { lock.withLock { recs } }
    public func record(_ peerID: String) -> PairRecord? { lock.withLock { recs.first { $0.peerDeviceID == peerID } } }
    public func key(_ peerID: String) throws -> SymmetricKey {
        guard let k = lock.withLock({ keys[peerID] }) else { throw PairStoreError.notFound }
        return k
    }
    public func save(_ record: PairRecord, key: SymmetricKey) throws {
        lock.withLock {
            recs.removeAll { $0.peerDeviceID == record.peerDeviceID }
            recs.append(record)
            keys[record.peerDeviceID] = key
        }
        notify()
    }
    public func insertNew(_ record: PairRecord, key: SymmetricKey) throws {
        try lock.withLock {
            if let old = recs.first(where: { $0.peerDeviceID == record.peerDeviceID }) { throw PairStoreError.exists(old.peerName) }
            recs.append(record)
            keys[record.peerDeviceID] = key
        }
        notify()
    }
    public func update(_ peerID: String, _ change: (inout PairRecord) -> Void) throws {
        try lock.withLock {
            guard let i = recs.firstIndex(where: { $0.peerDeviceID == peerID }) else { throw PairStoreError.notFound }
            change(&recs[i])
        }
        notify()
    }
    public func remove(_ peerID: String) throws {
        lock.withLock { recs.removeAll { $0.peerDeviceID == peerID }; keys[peerID] = nil }
        notify()
    }
    private func notify() { DispatchQueue.main.async { [weak self] in self?.changed?() } }
}

/// The hosting helper, faked: hosting on/off, a session from "MacBook Air", a pairing window that plays out by itself.
public final class FakeHostService: HostServiceControlling {
    public private(set) var state: HostingState { didSet { onChange?(state) } }
    public var onChange: ((HostingState) -> Void)?
    let store: PairStore
    private var pairingTimers: [DispatchWorkItem] = []

    public init(state: HostingState = .on(FakeData.snapshot()), store: PairStore) {
        self.state = state; self.store = store
    }

    var snapshot: HostStatusSnapshot? {
        switch state { case .on(let s): return s; case .devAgent(let s): return s; default: return nil }
    }
    private func setSnapshot(_ change: (inout HostStatusSnapshot) -> Void) {
        guard var s = snapshot else { return }
        change(&s)
        if case .devAgent = state { state = .devAgent(s) } else { state = .on(s) }
    }

    public func setHostingEnabled(_ on: Bool) throws {
        if on {
            state = .starting
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.state = .on(FakeData.snapshot()) }
        } else {
            pairingTimers.forEach { $0.cancel() }
            state = .off
        }
    }

    public func openPairing() async throws -> PairingWindowInfo {
        let info = PairingWindowInfo(code: "482913", expires: Date().addingTimeInterval(300), state: .waiting)
        await MainActor.run {
            pairingTimers.forEach { $0.cancel() }
            setSnapshot { $0.pairing = info }
            script(info)
        }
        return info
    }

    private func script(_ info: PairingWindowInfo) {
        #if DEBUG
        let mode = ProcessInfo.processInfo.environment["REMOTE_FAKE_PAIRING"] ?? "ok"
        #else
        let mode = "ok"
        #endif
        func after(_ t: TimeInterval, _ f: @escaping () -> Void) {
            let w = DispatchWorkItem(block: f)
            pairingTimers.append(w)
            DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: w)
        }
        var i = info
        switch mode {
        case "none": return
        case "expire":
            after(5) { [weak self] in i.state = .expired; self?.setSnapshot { $0.pairing = i } }
        default:
            after(4) { [weak self] in
                i.state = .inProgress; i.peerAddress = "192.168.1.21"
                self?.setSnapshot { $0.pairing = i }
            }
            after(6) { [weak self] in
                guard let self else { return }
                if mode == "wrong" {
                    i.state = .wrongCode
                } else {
                    var r = FakeData.air
                    i.state = .paired; i.peerName = "MacBook Air"; i.peerDeviceID = r.peerDeviceID; i.peerKind = r.kind
                    r.peerMayControlMe = true
                    try? self.store.save(r, key: SymmetricKey(size: .bits256))
                }
                self.setSnapshot { $0.pairing = i; $0.lastEvent = mode == "wrong" ? "Wrong code from 192.168.1.21" : nil }
            }
        }
    }

    public func closePairing() {
        pairingTimers.forEach { $0.cancel() }
        setSnapshot { $0.pairing = nil }
    }
    public func disconnectSession() { setSnapshot { $0.session = nil } }
    public func bringWindowsHere() {}
    public func requestPermission(_ p: HostPermission) async -> Bool {
        try? await Task.sleep(nanoseconds: 500_000_000)
        await MainActor.run {
            setSnapshot { s in
                if p == .screenRecording { s.screenRecording = true } else { s.accessibility = true }
            }
        }
        return true
    }
    /// For previews: replace the state outright.
    public func set(_ s: HostingState) { state = s }
}

/// The typing side of pairing, faked by code (see the top of this file).
public struct FakePairingClient: PairingConnecting {
    public init() {}
    public func pair(address: PeerAddress, code: String, me: DeviceIdentity, store: PairStore) async throws -> PairRecord {
        try await Task.sleep(nanoseconds: 1_200_000_000)
        switch code {
        case "000000": throw PairingError.wrongCode
        case "111111": throw PairingError.busy
        case "222222": throw PairingError.unreachable("connection refused")
        case "333333": throw PairingError.notPairing
        case "444444": throw PairingError.version
        case "555555": try await Task.sleep(nanoseconds: 60_000_000_000); throw PairingError.timeout
        case "482913": break
        default: throw PairingError.wrongCode
        }
        let r = PairRecord(peerDeviceID: UUID().uuidString, peerName: address.host.replacingOccurrences(of: ".local", with: ""),
                           peerModel: "Mac14,2", peerMayControlMe: false, peerAllowsMe: nil, addresses: [address],
                           lastAddress: address)
        try store.save(r, key: SymmetricKey(size: .bits256))
        return r
    }
    public func unpair(_ record: PairRecord, me: DeviceIdentity, store: PairStore) async {
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? store.remove(record.peerDeviceID)
    }
}

public final class FakeTailscale: TailscaleListing {
    let list: [TailscalePeer]?
    public init(_ list: [TailscalePeer]? = FakeData.tailnet) { self.list = list }
    public var available: Bool { list != nil }
    public func peers() async -> [TailscalePeer]? { list }
}

final class FakeBonjour: BonjourBrowsing {
    var onChange: (([BonjourService]) -> Void)?
    let list: [BonjourService]
    init(_ list: [BonjourService] = FakeData.bonjour) { self.list = list }
    func start() { let l = list; DispatchQueue.main.async { [weak self] in self?.onChange?(l) } }
    func stop() {}
}

extension RemoteServices {
    /// Fakes only: never touches the real pairing or hosting code, the network, or the computer name.
    public static func fake(hosting: HostingState? = nil, records: [PairRecord] = FakeData.records) -> RemoteServices {
        let store = FakePairStore(records: records)
        let host = FakeHostService(state: hosting ?? .on(FakeData.snapshot()), store: store)
        return RemoteServices(store: store, host: host, pairing: FakePairingClient(), tailscale: FakeTailscale(),
                              me: FakeData.me, isFake: true, makeBonjour: { FakeBonjour() },
                              observeStore: { h in store.changed = h; return store })
    }
}
