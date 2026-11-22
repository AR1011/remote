import Foundation
import Network
import dnssd
import Shared

/// One Remote host seen on the LAN through Bonjour.
public struct BonjourService: Equatable, Sendable {
    public var serviceName: String
    public var txt: DiscoveryTXT
    /// What to dial: `hn.local` from the TXT record, else the resolved target host.
    public var host: String
    /// The resolved port; `defaultPort` until the resolve answers.
    public var port: UInt16
    /// Still in the browse results. A vanished service stays in the list, not present, for `BonjourBrowser.linger`.
    public var present: Bool
    public var lastSeen: Date
    public init(serviceName: String, txt: DiscoveryTXT, host: String, port: UInt16, present: Bool = true,
                lastSeen: Date = Date()) {
        self.serviceName = serviceName; self.txt = txt; self.host = host; self.port = port; self.present = present
        self.lastSeen = lastSeen
    }
}

/// A source of Bonjour results, so PeerDirectory can be driven by a fake.
public protocol BonjourBrowsing: AnyObject {
    /// Called on the main queue with the whole current list.
    var onChange: (([BonjourService]) -> Void)? { get set }
    func start()
    func stop()
}

/// Browses `_rremote._tcp` with NWBrowser (TXT included) and resolves each service's port once with
/// DNSServiceResolve. Never connects to a host: an inbound connection would replace a running session there.
public final class BonjourBrowser: BonjourBrowsing {
    public static let linger: TimeInterval = 60
    public var onChange: (([BonjourService]) -> Void)?
    private let queue = DispatchQueue(label: "remote.bonjour.browse")
    private var browser: NWBrowser?
    private var services: [String: BonjourService] = [:]   // by service name (+ domain); queue only
    private var ports: [String: UInt16] = [:]
    private var resolving: Set<String> = []
    private var pruneTimer: DispatchSourceTimer?

    public init() {}

    public func start() {
        queue.async { [self] in
            guard browser == nil else { return }
            let params = NWParameters()
            params.includePeerToPeer = false
            let b = NWBrowser(for: .bonjourWithTXTRecord(type: bonjourServiceType, domain: nil), using: params)
            b.browseResultsChangedHandler = { [weak self] results, _ in self?.apply(results) }
            b.stateUpdateHandler = { [weak self] st in
                if case .failed = st { self?.queue.async { self?.restart() } }
            }
            b.start(queue: queue)
            browser = b
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 10, repeating: 10)
            t.setEventHandler { [weak self] in self?.prune() }
            t.resume()
            pruneTimer = t
        }
    }

    /// Also marks every service as not present (seen now): a browser that restarts and reports nothing must not
    /// leave a Mac that went away looking online.
    public func stop() {
        queue.async { [self] in
            browser?.cancel(); browser = nil
            pruneTimer?.cancel(); pruneTimer = nil
            let now = Date()
            for (k, var s) in services where s.present { s.present = false; s.lastSeen = now; services[k] = s }
            publish()
        }
    }

    private func restart() {
        browser?.cancel(); browser = nil
        pruneTimer?.cancel(); pruneTimer = nil
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.start() }
    }

    private func apply(_ results: Set<NWBrowser.Result>) {
        let now = Date()
        var seen: Set<String> = []
        for r in results {
            guard case let .service(name, type, domain, _) = r.endpoint,
                  case let .bonjour(record) = r.metadata,
                  let txt = DiscoveryTXT(dictionary: record.dictionary) else { continue }
            let key = "\(name).\(domain)"
            seen.insert(key)
            let host = txt.localHostName.isEmpty ? (services[key]?.host ?? "") : "\(txt.localHostName).local"
            services[key] = BonjourService(serviceName: name, txt: txt, host: host, port: ports[key] ?? defaultPort,
                                           present: true, lastSeen: now)
            if ports[key] == nil { resolve(key: key, name: name, type: type, domain: domain) }
        }
        for (k, var s) in services where !seen.contains(k) && s.present {
            s.present = false
            services[k] = s
        }
        publish()
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-Self.linger)
        let before = services.count
        services = services.filter { $0.value.present || $0.value.lastSeen > cutoff }
        if services.count != before { publish() }
    }

    private func publish() {
        let list = services.values.sorted { $0.txt.name.localizedStandardCompare($1.txt.name) == .orderedAscending }
        DispatchQueue.main.async { [weak self] in self?.onChange?(list) }
    }

    // MARK: resolve (port, and the target host when the TXT has no `hn`)

    private final class ResolveBox {
        let key: String
        weak var owner: BonjourBrowser?
        var ref: DNSServiceRef?
        init(key: String, owner: BonjourBrowser) { self.key = key; self.owner = owner }
    }

    private func resolve(key: String, name: String, type: String, domain: String) {
        guard !resolving.contains(key) else { return }
        resolving.insert(key)
        let box = ResolveBox(key: key, owner: self)
        let ctx = Unmanaged.passRetained(box).toOpaque()
        var r: DNSServiceRef?
        let err = DNSServiceResolve(&r, 0, 0, name, type, domain, { _, _, _, err, _, target, port, _, _, ctx in
            guard let ctx else { return }
            let box = Unmanaged<ResolveBox>.fromOpaque(ctx).takeUnretainedValue()
            let host = target.map { String(cString: $0) } ?? ""
            box.owner?.resolved(box, err == kDNSServiceErr_NoError ? UInt16(bigEndian: port) : nil, host: host)
        }, ctx)
        guard err == kDNSServiceErr_NoError, let r else {
            resolving.remove(key)
            Unmanaged<ResolveBox>.fromOpaque(ctx).release()
            return
        }
        box.ref = r
        DNSServiceSetDispatchQueue(r, queue)
        // Give up after 5 s; the next browse change tries again.
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finish(box, ctx: ctx) }
    }

    private func resolved(_ box: ResolveBox, _ port: UInt16?, host: String) {
        guard box.ref != nil else { return }
        if let port {
            ports[box.key] = port
            if var s = services[box.key] {
                s.port = port
                if s.host.isEmpty { s.host = host.hasSuffix(".") ? String(host.dropLast()) : host }
                services[box.key] = s
                publish()
            }
        }
        finish(box, ctx: Unmanaged.passUnretained(box).toOpaque())
    }

    private func finish(_ box: ResolveBox, ctx: UnsafeMutableRawPointer) {
        guard let r = box.ref else { return }   // already finished
        DNSServiceRefDeallocate(r)
        box.ref = nil
        resolving.remove(box.key)
        Unmanaged<ResolveBox>.fromOpaque(ctx).release()
    }
}
