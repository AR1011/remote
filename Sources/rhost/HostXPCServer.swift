import Foundation
import Shared
import Pairing
import HostServiceAPI

/// The helper's end of the UI ↔ helper IPC: exports HostServiceXPC on the Mach service dev.remote.host.xpc, which
/// launchd registers from the job's MachServices (the SMAppService plist and the dev agent both declare it). Only
/// code signed as dev.remote.rclient (plus our team on team builds) may connect.
final class HostXPCServer: NSObject, NSXPCListenerDelegate {
    private let listener = NSXPCListener(machServiceName: hostServiceMachName)
    /// Main. One status listener per UI connection.
    private var subscribers: [ObjectIdentifier: HostStatusListenerXPC] = [:]
    private let requirement = HostSigning.requirement(identifier: HostSigning.uiIdentifier)

    func start() {
        listener.delegate = self
        listener.resume()
        log("xpc: listening on \(hostServiceMachName) for \(requirement)")
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.setCodeSigningRequirement(requirement)
        c.exportedInterface = HostXPCInterface.service()
        c.exportedObject = HostXPCEndpoint(server: self, conn: c)
        let id = ObjectIdentifier(c)
        c.invalidationHandler = { [weak self] in DispatchQueue.main.async { self?.subscribers[id] = nil } }
        c.interruptionHandler = { [weak self] in DispatchQueue.main.async { self?.subscribers[id] = nil } }
        c.resume()
        log("xpc: connection from pid \(c.processIdentifier)")
        return true
    }

    /// Main.
    func subscribe(_ l: HostStatusListenerXPC, for c: NSXPCConnection) {
        subscribers[ObjectIdentifier(c)] = l
        l.statusChanged(HostJSON.encode(HostController.shared.snapshot()))
    }

    /// Main.
    func broadcast(_ s: HostStatusSnapshot) {
        guard !subscribers.isEmpty else { return }
        let d = HostJSON.encode(s)
        subscribers.values.forEach { $0.statusChanged(d) }
    }
}

/// One per UI connection. XPC calls arrive on the connection's queue; everything hops to main.
final class HostXPCEndpoint: NSObject, HostServiceXPC {
    private weak var server: HostXPCServer?
    private weak var conn: NSXPCConnection?
    init(server: HostXPCServer, conn: NSXPCConnection) { self.server = server; self.conn = conn }

    private var host: HostController { HostController.shared }

    func snapshot(_ reply: @escaping (Data) -> Void) {
        DispatchQueue.main.async { reply(HostJSON.encode(self.host.snapshot())) }
    }

    func subscribe(_ listener: HostStatusListenerXPC) {
        DispatchQueue.main.async { if let c = self.conn { self.server?.subscribe(listener, for: c) } }
    }

    func openPairing(_ reply: @escaping (Data?, String?) -> Void) {
        DispatchQueue.main.async {
            guard self.host.listening else { reply(nil, "Remote Host isn’t listening yet."); return }
            reply(HostJSON.encode(self.host.openPairing()), nil)
        }
    }

    func closePairing() { DispatchQueue.main.async { self.host.closePairing() } }

    func disconnectSession() { DispatchQueue.main.async { self.host.disconnectSession() } }

    func bringWindowsHere() { DispatchQueue.main.async { self.host.bringWindowsHere() } }

    func requestPermission(_ name: String, reply: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            guard let p = HostPermission(rawValue: name) else { reply(false); return }
            log("xpc: permission request: \(name)")
            reply(self.host.requestPermission(p))
        }
    }
}
