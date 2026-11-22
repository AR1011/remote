import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI
import HostServiceAPI
import Pairing

/// The UI's view of hosting ("Allow this Mac to be controlled"), over HostServiceControlling. Main queue only.
public final class HostingModel: ObservableObject {
    @Published public private(set) var state: HostingState
    /// The last error from turning hosting on or off, shown under the switch.
    @Published var error: String?
    /// Permissions whose request came back refused: their button becomes "Open System Settings".
    @Published var refused: Set<HostPermission> = []
    @Published var requesting: Set<HostPermission> = []
    /// Accessibility for Remote itself (the UI and its sessions), needed for "Send all shortcuts".
    @Published var remoteAccessibility = true
    let service: HostServiceControlling
    private let fake: Bool

    public init(service: HostServiceControlling, fake: Bool = false) {
        self.service = service
        self.fake = fake
        state = service.state
        service.onChange = { [weak self] s in
            if Thread.isMainThread { self?.state = s } else { DispatchQueue.main.async { self?.state = s } }
        }
        refreshRemoteAccessibility()
    }

    var snapshot: HostStatusSnapshot? {
        switch state {
        case .on(let s): return s
        case .devAgent(let s): return s
        default: return nil
        }
    }
    /// The switch position: on while the agent is registered (starting, on, failed: not responding, or waiting
    /// for approval) or run by the dev LaunchAgent. `.failed` shows On, because the job is still registered and the
    /// helper may still be listening: turning the switch off is what unregisters it.
    var isOn: Bool {
        switch state {
        case .on, .devAgent, .starting, .requiresApproval, .failed: return true
        case .off: return false
        }
    }
    var isDevAgent: Bool { if case .devAgent = state { return true } else { return false } }
    /// Who is controlling this Mac right now.
    var controlledBy: HostSessionInfo? { snapshot?.session }

    func setEnabled(_ on: Bool) {
        error = nil
        do { try service.setHostingEnabled(on) } catch { self.error = "\(error.localizedDescription)" }
    }

    func request(_ p: HostPermission) {
        if refused.contains(p) { openPrivacyPane(p); return }
        requesting.insert(p)
        Task { @MainActor in
            let ok = await service.requestPermission(p)
            requesting.remove(p)
            if !ok { refused.insert(p) }
        }
    }

    func granted(_ p: HostPermission) -> Bool? {
        guard let s = snapshot else { return nil }
        return p == .screenRecording ? s.screenRecording : s.accessibility
    }

    func refreshRemoteAccessibility() {
        remoteAccessibility = fake ? true : AXIsProcessTrusted()
    }

    func openPrivacyPane(_ p: HostPermission?) {
        let anchor: String
        switch p {
        case .screenRecording?: anchor = "Privacy_ScreenCapture"
        case .accessibility?, nil: anchor = "Privacy_Accessibility"
        }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(u) }
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func openFirewall() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall") { NSWorkspace.shared.open(u) }
    }
}
