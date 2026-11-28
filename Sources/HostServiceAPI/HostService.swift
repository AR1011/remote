import Foundation
import ServiceManagement
import Shared
import Pairing

/// The UI's side of hosting: turns the helper's SMAppService agent on and off, and talks to the helper over XPC.
/// Main queue only. While the dev LaunchAgent (~/Library/LaunchAgents/dev.remote.rhost.plist) exists, the state is
/// `.devAgent` and the SMAppService job is never registered: both would claim the Mach service name.
public final class HostService: HostServiceControlling, @unchecked Sendable {   // main queue only
    public static let shared = HostService()

    public private(set) var state: HostingState = .off {
        didSet { if state != oldValue { onChange?(state) } }
    }
    public var onChange: ((HostingState) -> Void)?

    private let agent = SMAppService.agent(plistName: HostPaths.agentPlistName)
    private var client: HostXPCClient?
    private var snapshot: HostStatusSnapshot?
    /// When we started waiting for the first snapshot of an enabled helper; `.failed` after 20 s.
    private var waitingSince: Date?
    private var timer: Timer?
    private var unregisteredForDevAgent = false

    private init() {
        refresh()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private var devAgentInstalled: Bool { FileManager.default.fileExists(atPath: HostPaths.devAgentPlist.path) }

    /// Recomputes `state` from the dev agent, the SMAppService status and the last snapshot.
    public func refresh() {
        if devAgentInstalled {
            // Both jobs would claim the Mach service: drop the SMAppService registration (once; the dev agent hosts).
            if !unregisteredForDevAgent, agent.status == .enabled || agent.status == .requiresApproval {
                unregisteredForDevAgent = true
                do { try agent.unregister(); log("hosting: the dev LaunchAgent is installed; unregistered the SMAppService agent") }
                catch { log("hosting: cannot unregister the SMAppService agent: \(error.localizedDescription)") }
            }
            connect()
            state = .devAgent(snapshot)
            return
        }
        unregisteredForDevAgent = false
        switch agent.status {
        case .enabled:
            // The job may belong to another copy of Remote (an old build somewhere else registered the same label):
            // then this copy's status reads enabled, but launchd runs the other helper, which uses its own code and
            // key store. Register this copy's helper again, once per launch.
            if !reregistered, let other = HelperProcess.foreignHelper(ours: HelperProcess.bundledHelperPath) {
                reregister("Remote Host is running from another copy of Remote (\(other))")
                return
            }
            if !reregistered, HelperProcess.staleHelper(ours: HelperProcess.bundledHelperPath) {
                reregister("Remote Host is still running from before this copy was updated")
                return
            }
            connect()
            // Remote.app was replaced in place while hosting: launchd still runs the old helper from memory.
            if !reregistered, let s = snapshot, let mine = HelperProcess.bundledHelperBuild, s.helperBuild != mine {
                reregister("Remote Host runs \(s.helperBuild ?? "an older build"), this copy has \(mine)")
                return
            }
            if let s = snapshot { state = .on(s); waitingSince = nil; return }
            let since = waitingSince ?? Date()
            waitingSince = since
            if Date().timeIntervalSince(since) > 20 {
                // Nothing answers (the job can't start, or isn't ours and isn't running): one re-registration first.
                if !reregistered { reregister("no answer from Remote Host for 20 s"); return }
                state = .failed("Remote Host isn’t responding.")
            } else {
                state = .starting
            }
        case .requiresApproval:
            disconnect()
            state = .requiresApproval
        default:   // .notRegistered, .notFound
            disconnect()
            state = .off
        }
    }

    /// Set after the one re-registration a launch may do.
    private var reregistered = false

    /// Unregisters the agent (that boots out the job, whichever copy registered it) and registers this copy's.
    private func reregister(_ why: String) {
        reregistered = true
        log("hosting: \(why): registering this copy's helper again")
        disconnect()
        do {
            try agent.unregister()
            try agent.register()
        } catch {
            log("hosting: re-registering failed: \(error.localizedDescription)")
        }
        state = .starting
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refresh() }
    }

    private func connect() {
        guard client == nil else { return }
        let c = HostXPCClient()
        c.onSnapshot = { [weak self] s in self?.snapshot = s; self?.refresh() }
        c.onInterrupted = { [weak self] in
            guard let self else { return }
            // Keep waitingSince: a helper that keeps dying must end in .failed, not .starting forever.
            self.snapshot = nil
            self.refresh()
        }
        client = c
        c.subscribe()
    }

    private func disconnect() {
        client?.invalidate()
        client = nil
        snapshot = nil
        waitingSince = nil
    }

    public func setHostingEnabled(_ on: Bool) throws {
        if devAgentInstalled { throw HostServiceError.managedByDevAgent }
        do {
            if on {
                if agent.status != .enabled { try agent.register() }
            } else {
                // Also on .requiresApproval, so a pending approval doesn't start hosting later.
                if agent.status != .notRegistered && agent.status != .notFound { try agent.unregister() }
            }
        } catch {
            refresh()
            // register() throws "Operation not permitted" when the user must approve it in Login Items.
            if on && agent.status == .requiresApproval { return }
            throw HostServiceError.register(error.localizedDescription)
        }
        refresh()
    }

    /// System Settings › General › Login Items, for `.requiresApproval`.
    public func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    public func openPairing() async throws -> PairingWindowInfo {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<PairingWindowInfo, Error>) in
            DispatchQueue.main.async {
                guard let c = self.client else { k.resume(throwing: HostServiceError.notRunning); return }
                c.openPairing { k.resume(with: $0) }
            }
        }
    }

    public func closePairing() { client?.closePairing() }
    public func disconnectSession() { client?.disconnectSession() }
    public func bringWindowsHere() { client?.bringWindowsHere() }

    public func requestPermission(_ p: HostPermission) async -> Bool {
        await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
            DispatchQueue.main.async {
                guard let c = self.client else { k.resume(returning: false); return }
                c.requestPermission(p) { k.resume(returning: $0) }
            }
        }
    }
}
