import Foundation
import Network
import Shared

/// The host's inner TLS listener, rebuilt with a new PSK set on the same port whenever the pair store or the pairing
/// window changes. Connections accepted earlier keep working across a rebuild.
/// All calls and callbacks are on `queue`.
public final class PairListener {
    public let queue: DispatchQueue
    private let host: NWEndpoint.Host?
    private var listener: NWListener?
    private var generation = 0
    /// Completions of start() calls whose attempt was superseded by a later start(): they get the later result.
    private var pending: [(Bool) -> Void] = []
    /// The bound port, known once the first start succeeded; later rebuilds bind it again.
    public private(set) var port: NWEndpoint.Port?
    public var newConnectionHandler: ((NWConnection) -> Void)?

    /// `host` nil binds every address; "127.0.0.1" is the helper's inner listener behind Relay.
    public init(queue: DispatchQueue, host: NWEndpoint.Host? = "127.0.0.1", port: NWEndpoint.Port? = nil) {
        self.queue = queue; self.host = host; self.port = port
    }

    /// Starts (or replaces) the listener with `params`. The first start binds `port` (or any free port); later
    /// calls rebind the same port, retrying for up to `retryFor` seconds. `completion(false)` means it couldn't:
    /// the helper then exits 75 so launchd restarts it. A start() made while another is still binding supersedes it;
    /// both completions then get the later result.
    public func start(_ params: NWParameters, retryFor: TimeInterval = 2, completion: @escaping (Bool) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        generation += 1
        let gen = generation
        pending.append(completion)
        let deadline = Date().addingTimeInterval(retryFor)
        guard let old = listener else { attempt(params, gen: gen, deadline: deadline); return }
        // The port is free again only once the old listener reports .cancelled (binding earlier gets EADDRINUSE).
        // Until then it keeps accepting, and those connections are as valid as any accepted before the rebuild.
        listener = nil
        var started = false
        var keep: NWListener? = old   // alive until it has reported .cancelled
        let go: () -> Void = { [weak self] in
            guard !started else { return }
            started = true
            keep?.stateUpdateHandler = nil
            keep = nil
            self?.attempt(params, gen: gen, deadline: deadline)
        }
        old.stateUpdateHandler = { st in
            switch st {
            case .cancelled, .failed: go()
            default: break
            }
        }
        old.cancel()
        queue.asyncAfter(deadline: .now() + 0.5, execute: go)   // in case .cancelled never comes
    }

    public func cancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        generation += 1
        let p = pending; pending = []
        p.forEach { $0(false) }
        listener?.newConnectionHandler = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
    }

    private func complete(_ gen: Int, _ ok: Bool) {
        guard gen == generation else { return }
        let p = pending; pending = []
        p.forEach { $0(ok) }
    }

    private func attempt(_ params: NWParameters, gen: Int, deadline: Date) {
        guard gen == generation else { return }
        let params = params.copy()
        params.allowLocalEndpointReuse = true
        let p = port ?? .any
        if let host { params.requiredLocalEndpoint = .hostPort(host: host, port: p) }
        let l: NWListener
        do {
            l = host == nil && port != nil ? try NWListener(using: params, on: port!) : try NWListener(using: params)
        } catch {
            retry(params, gen: gen, deadline: deadline, why: "\(error)")
            return
        }
        var done = false
        l.newConnectionHandler = { [weak self] c in
            guard let self else { c.cancel(); return }
            self.newConnectionHandler?(c)
        }
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard let self, let l, gen == self.generation else { return }
            switch st {
            case .ready:
                guard !done else { return }
                done = true
                if self.port == nil { self.port = l.port }
                self.complete(gen, true)
            case .failed(let e):
                l.cancel()
                if self.listener === l { self.listener = nil }
                guard !done else { log("pair listener failed: \(e)"); return }
                done = true
                self.retry(params, gen: gen, deadline: deadline, why: "\(e)")
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    private func retry(_ params: NWParameters, gen: Int, deadline: Date, why: String) {
        guard Date() < deadline else {
            log("pair listener: cannot bind \(port.map { "\($0)" } ?? "a port"): \(why)")
            complete(gen, false)
            return
        }
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.attempt(params, gen: gen, deadline: deadline)
        }
    }
}
