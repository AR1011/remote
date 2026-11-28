import SwiftUI
import HostServiceAPI
import Pairing
import Shared

/// Settings › This Mac: the hosting switch, the permissions it needs, the port, and "Share clipboard".
public struct HostingSettingsView: View {
    @ObservedObject var hosting: HostingModel
    let me: DeviceIdentity
    @State private var confirmOff = false
    @State private var shareClipboard = ClipboardSetting.enabled
    @State private var clipboardSaveFailed = false

    /// This Mac's addresses (Launcher passes the live ones); nil hides the section.
    @ObservedObject private var addresses: ThisMacAddresses
    private let showAddresses: Bool

    public init(hosting: HostingModel, me: DeviceIdentity, addresses: ThisMacAddresses? = nil) {
        self.hosting = hosting; self.me = me
        self.addresses = addresses ?? ThisMacAddresses(fixed: [])
        showAddresses = addresses != nil
    }

    public var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    ZStack {
                        Circle().fill(hosting.snapshot != nil ? Color.accentColor : Color.secondary.opacity(0.2))
                        Image(systemName: hosting.controlledBy != nil ? "display.2" : "display")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(hosting.snapshot != nil ? Color.white : Color.primary)
                    }
                    .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow this Mac to be controlled").font(.system(size: 15, weight: .semibold))
                        Text(statusLine).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(get: { hosting.isOn }, set: { on in
                        if on { hosting.setEnabled(true) } else { confirmOff = true }
                    }))
                    .toggleStyle(RemoteSwitch())
                    .labelsHidden()
                    .disabled(hosting.isDevAgent)
                }
                .padding(.vertical, 2)
                if case .requiresApproval = hosting.state {
                    HStack {
                        Label("Allow Remote Host in Login Items", systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Login Items") { hosting.openLoginItems() }
                    }
                }
                if case .failed(let why) = hosting.state {
                    Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                if let e = hosting.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                if hosting.isDevAgent {
                    Label("Managed by the dev LaunchAgent (~/Library/LaunchAgents/dev.remote.rhost.plist)", systemImage: "hammer")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Paired Macs that may control this Mac can connect while this is on, even when Remote isn't open. Other Macs find it as “\(me.name)”.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .confirmationDialog("Turn off hosting?", isPresented: $confirmOff) {
                Button("Turn Off", role: .destructive) { hosting.setEnabled(false) }
            } message: {
                Text("Any session ends, and the virtual displays go away, so a Mac with its lid closed can sleep.")
            }

            if showAddresses && hosting.snapshot != nil && !addresses.entries.isEmpty {
                Section {
                    ThisMacAddressRows(model: addresses)
                } header: {
                    Text("Addresses")
                } footer: {
                    Text("Nearby Macs find this one by itself. From elsewhere, use Add Mac by Address on the other Mac with one of these.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .task(id: hosting.snapshot?.port) { await addresses.load(port: hosting.snapshot?.port ?? defaultPort) }
            }

            Section {
                PermissionRow(title: "Screen Recording", detail: "To send this Mac's screens.", granted: hosting.granted(.screenRecording),
                              refused: hosting.refused.contains(.screenRecording), busy: hosting.requesting.contains(.screenRecording),
                              action: { hosting.request(.screenRecording) })
                PermissionRow(title: "Accessibility", detail: "To type and click for the other Mac.", granted: hosting.granted(.accessibility),
                              refused: hosting.refused.contains(.accessibility), busy: hosting.requesting.contains(.accessibility),
                              action: { hosting.request(.accessibility) })
            } header: {
                Text("Remote Host")
            } footer: {
                Text(hosting.snapshot == nil
                     ? "Turn on hosting to check these. Remote Host is the part of Remote that runs in the background."
                     : "Remote Host is the part of Remote that runs in the background. System Settings lists its Screen Recording permission under \"Remote\" and its Accessibility under \"Remote Host\". After a Screen Recording grant it restarts by itself.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                PermissionRow(title: "Accessibility", detail: "For “Send all shortcuts” while you control another Mac.",
                              granted: hosting.remoteAccessibility, refused: true, busy: false,
                              action: { hosting.openPrivacyPane(.accessibility) })
            } header: {
                Text("Remote")
            }

            Section {
                Toggle(isOn: Binding(get: { shareClipboard }, set: { on in
                    do { try ClipboardSetting.setEnabled(on); clipboardSaveFailed = false } catch { clipboardSaveFailed = true }
                    shareClipboard = ClipboardSetting.enabled   // what is in effect: the old value when the save failed
                })) {
                    Text("Share clipboard")
                    Text("Copy on one Mac and paste on the other during a session")
                }
            } header: {
                Text("Clipboard")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if clipboardSaveFailed {
                        Text("Couldn't save the setting. It is still \(shareClipboard ? "on" : "off").")
                            .font(.caption).foregroundStyle(.red)
                    }
                    Text("While a session runs, text and images you copy on one Mac can be pasted on the other. Both Macs must have this on. It applies to the next session. macOS may ask on each Mac whether Remote, or Remote Host on the Mac being controlled, may paste from other apps. Allow it, or set it to Always Allow in System Settings, Privacy & Security, Paste from Other Apps.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Network") {
                LabeledContent("Port") {
                    Text(verbatim: "\(hosting.snapshot?.port ?? 7878)").monospacedDigit()
                }
                HStack {
                    Text("If the macOS firewall is on, it must allow Remote Host.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Firewall Settings…") { hosting.openFirewall() }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var statusLine: String {
        if let s = hosting.controlledBy { return "\(s.peerName) is controlling this Mac" }
        switch hosting.state {
        case .off: return "Off. Other Macs can't see or control this Mac."
        case .requiresApproval: return "Waiting for approval in Login Items"
        case .starting: return "Starting…"
        case .on(let s):
            if !s.listening { return "Not listening on port \(s.port). Is another app using it?" }
            if !s.screenRecording { return "Needs Screen Recording permission" }
            return "Waiting for a connection · \(s.virtualDisplays == 1 ? "1 screen" : "\(s.virtualDisplays) screens") ready"
        case .devAgent: return "Running from the dev LaunchAgent"
        case .failed: return "Couldn't start"
        }
    }
}

struct PermissionRow: View {
    let title: String
    let detail: String
    /// nil = unknown (hosting is off).
    let granted: Bool?
    let refused: Bool
    let busy: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: granted == true ? "checkmark.circle.fill" : granted == false ? "exclamationmark.circle.fill" : "circle.dashed")
                .foregroundStyle(granted == true ? Color.green : granted == false ? Color.orange : Color.secondary)
                .font(.system(size: 15))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(granted == true ? "Allowed" : granted == false ? detail : "Unknown while hosting is off")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if granted == false {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Button(refused ? "Open System Settings" : "Request…", action: action)
                }
            }
        }
    }
}
