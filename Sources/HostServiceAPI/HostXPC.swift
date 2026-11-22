import Foundation
import Security
import Shared
import Pairing

// The UI ↔ helper IPC: NSXPCConnection to the Mach service
// dev.remote.host.xpc, which launchd owns for the helper's job. Each side checks the other's code signature.
// Payloads are JSON Data, so the @objc protocol stays small.

public enum HostXPCInterface {
    /// The interface of HostServiceXPC, with subscribe's argument sent as a proxy. Both ends must use this.
    public static func service() -> NSXPCInterface {
        let i = NSXPCInterface(with: HostServiceXPC.self)
        i.setInterface(NSXPCInterface(with: HostStatusListenerXPC.self),
                       for: #selector(HostServiceXPC.subscribe(_:)), argumentIndex: 0, ofReply: false)
        return i
    }
}

public enum HostSigning {
    public static let uiIdentifier = "dev.remote.rclient"
    public static let helperIdentifier = "dev.remote.rhost"

    /// The TeamIdentifier of the running code; nil for ad-hoc (the default dev build).
    public static let ownTeamID: String? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var st: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &st) == errSecSuccess, let st else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(st, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let d = info as? [String: Any] else { return nil }
        return d[kSecCodeInfoTeamIdentifier as String] as? String
    }()

    /// The requirement a peer must meet: its identifier, plus our team on team-signed builds.
    public static func requirement(identifier: String) -> String {
        var r = "identifier \"\(identifier)\""
        if let t = ownTeamID { r += " and anchor apple generic and certificate leaf[subject.OU] = \"\(t)\"" }
        return r
    }
}

public enum HostJSON {
    public static func encode<T: Encodable>(_ v: T) -> Data { (try? JSONEncoder().encode(v)) ?? Data() }
    public static func decode<T: Decodable>(_ t: T.Type, _ d: Data) -> T? { try? JSONDecoder().decode(t, from: d) }
}

public enum HostServiceError: Error, LocalizedError, Equatable {
    case managedByDevAgent, notRunning, helper(String), register(String)
    public var errorDescription: String? {
        switch self {
        case .managedByDevAgent: return "Hosting is managed by the dev LaunchAgent (dev.remote.rhost)."
        case .notRunning: return "Remote Host isn’t running."
        case .helper(let s): return s
        case .register(let s): return "Couldn’t turn hosting on: \(s)"
        }
    }
}

/// A connection to the helper. HostService uses it, and so does `Remote --host-service` (the IPC test CLI).
/// Callbacks come on the main queue.
public final class HostXPCClient: NSObject, HostStatusListenerXPC {
    /// Each snapshot the helper pushes after `subscribe()`.
    public var onSnapshot: ((HostStatusSnapshot) -> Void)?
    /// The helper went away (exited, or was never there). The connection reconnects on the next call.
    public var onInterrupted: (() -> Void)?
    private var conn: NSXPCConnection?
    private var subscribed = false

    public override init() { super.init() }

    public func connect() {
        guard conn == nil else { return }
        let c = NSXPCConnection(machServiceName: hostServiceMachName, options: [])
        c.remoteObjectInterface = HostXPCInterface.service()
        c.setCodeSigningRequirement(HostSigning.requirement(identifier: HostSigning.helperIdentifier))
        c.interruptionHandler = { [weak self] in
            DispatchQueue.main.async {
                self?.onInterrupted?()
                // launchd restarts the helper; subscribe again so pushes resume.
                if self?.subscribed == true {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.sendSubscribe() }
                }
            }
        }
        c.invalidationHandler = { [weak self, weak c] in
            DispatchQueue.main.async {
                guard let self, self.conn === c else { return }
                self.conn = nil
                self.onInterrupted?()
                // No such service yet (hosting just turned on, or the job isn't loaded): try again.
                if self.subscribed { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.sendSubscribe() } }
            }
        }
        c.resume()
        conn = c
    }

    public func invalidate() {
        subscribed = false
        let c = conn
        conn = nil
        c?.invalidate()
    }

    private func proxy(_ failed: @escaping (Error) -> Void) -> HostServiceXPC? {
        connect()
        return conn?.remoteObjectProxyWithErrorHandler { e in DispatchQueue.main.async { failed(e) } } as? HostServiceXPC
    }

    /// Push snapshots to onSnapshot from now on (and once at once).
    public func subscribe() {
        subscribed = true
        sendSubscribe()
    }

    private func sendSubscribe() {
        guard subscribed else { return }
        proxy { _ in }?.subscribe(self)
    }

    // HostStatusListenerXPC: called by the helper on an XPC queue.
    public func statusChanged(_ snapshot: Data) {
        guard let s = HostJSON.decode(HostStatusSnapshot.self, snapshot) else { return }
        DispatchQueue.main.async { self.onSnapshot?(s) }
    }

    /// One snapshot, or the error.
    public func snapshot(_ done: @escaping (Result<HostStatusSnapshot, Error>) -> Void) {
        let once = Once()
        guard let p = proxy({ e in once.run { done(.failure(e)) } }) else { done(.failure(HostServiceError.notRunning)); return }
        p.snapshot { d in
            let r: Result<HostStatusSnapshot, Error> = HostJSON.decode(HostStatusSnapshot.self, d).map { .success($0) }
                ?? .failure(HostServiceError.helper("bad snapshot"))
            DispatchQueue.main.async { once.run { done(r) } }
        }
    }

    public func openPairing(_ done: @escaping (Result<PairingWindowInfo, Error>) -> Void) {
        let once = Once()
        guard let p = proxy({ e in once.run { done(.failure(e)) } }) else { done(.failure(HostServiceError.notRunning)); return }
        p.openPairing { d, err in
            let r: Result<PairingWindowInfo, Error>
            if let d, let info = HostJSON.decode(PairingWindowInfo.self, d) { r = .success(info) }
            else { r = .failure(HostServiceError.helper(err ?? "Couldn’t open a pairing window")) }
            DispatchQueue.main.async { once.run { done(r) } }
        }
    }

    public func requestPermission(_ p: HostPermission, _ done: @escaping (Bool) -> Void) {
        let once = Once()
        guard let px = proxy({ _ in once.run { done(false) } }) else { done(false); return }
        px.requestPermission(p.rawValue) { ok in DispatchQueue.main.async { once.run { done(ok) } } }
    }

    public func closePairing() { proxy { _ in }?.closePairing() }
    public func disconnectSession() { proxy { _ in }?.disconnectSession() }
    public func bringWindowsHere() { proxy { _ in }?.bringWindowsHere() }
}

/// Runs its block at most once (an XPC reply and its error handler must not both resume a caller).
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ f: () -> Void) {
        lock.lock(); let first = !done; done = true; lock.unlock()
        if first { f() }
    }
}
