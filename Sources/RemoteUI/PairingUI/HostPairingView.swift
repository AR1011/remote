import Combine
import SwiftUI
import HostServiceAPI
import Pairing
import Shared

/// The Mac that shows the code ("Pair a new Mac"). The code and its state come from the helper's status snapshot.
public final class HostPairingModel: ObservableObject {
    @Published public var info: PairingWindowInfo?
    @Published public var opening = false
    @Published public var error: String?
    @Published public var hostingOn: Bool
    /// The "<peer> can control this Mac" toggle on the success screen (on by default on this side).
    @Published public var mayControl = true
    public let thisMacName: String
    /// This Mac's addresses, for the other Mac's Add Mac by Address.
    let addresses: ThisMacAddresses
    let hosting: HostingModel?
    let store: PairStore?
    private var sink: AnyCancellable?
    private var sawWindow = false

    /// A live model, driven by the hosting state.
    init(hosting: HostingModel, store: PairStore, thisMacName: String, addresses: ThisMacAddresses) {
        self.hosting = hosting; self.store = store; self.thisMacName = thisMacName; self.addresses = addresses
        hostingOn = hosting.snapshot != nil
        sink = hosting.$state.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.sync() }
    }

    /// A still model for previews and screenshots: no service behind it.
    public init(info: PairingWindowInfo?, hostingOn: Bool = true, thisMacName: String, addresses: [(String, String)] = []) {
        self.info = info; self.hostingOn = hostingOn; self.thisMacName = thisMacName
        self.addresses = ThisMacAddresses(fixed: addresses)
        hosting = nil; store = nil
    }

    private func sync() {
        guard let hosting else { return }
        hostingOn = hosting.snapshot != nil
        if let p = hosting.snapshot?.pairing {
            info = p; sawWindow = true
        } else if sawWindow, var i = info, i.state == .waiting || i.state == .inProgress {
            i.state = .closed; info = i   // closed by the helper (or the helper went away)
        }
    }

    public func open() {
        guard let hosting else { return }
        error = nil
        opening = true
        Task { @MainActor in
            do {
                let i = try await hosting.service.openPairing()
                info = hosting.snapshot?.pairing ?? i
                sawWindow = true
            } catch {
                self.error = "Couldn't open a pairing window: \(error.localizedDescription)"
            }
            opening = false
        }
    }

    public func cancel() {
        pendingOpen?.cancel(); pendingOpen = nil
        hosting?.service.closePairing()
    }

    private var pendingOpen: AnyCancellable?
    func turnOnHosting() {
        hosting?.setEnabled(true)
        // Open the window once the helper is up (unless the sheet was cancelled or closed first).
        pendingOpen = hosting?.$state.receive(on: DispatchQueue.main).sink { [weak self] s in
            if case .on = s { self?.pendingOpen?.cancel(); self?.pendingOpen = nil; self?.open() }
        }
    }

    /// The sheet's window closed with its title-bar button: the same as Close/Cancel, or Done on the success screen.
    func windowClosed() {
        if info?.state == .paired { done() } else { cancel() }
    }

    /// Applies the toggle on the success screen to the record that pairing created.
    func done() {
        guard let store, let id = info?.peerDeviceID else { return }
        if let r = store.record(id), r.peerMayControlMe != mayControl {
            try? store.update(r.peerDeviceID) { $0.peerMayControlMe = mayControl }
        }
    }
}

public struct HostPairingView: View {
    @ObservedObject var model: HostPairingModel
    /// Fixed time for screenshots; nil ticks live.
    let now: Date?
    let close: () -> Void
    public init(model: HostPairingModel, now: Date? = nil, close: @escaping () -> Void) {
        self.model = model; self.now = now; self.close = close
    }

    public var body: some View {
        Group {
            if let now { content(now) } else { TimelineView(.periodic(from: .now, by: 1)) { content($0.date) } }
        }
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        .task { await model.addresses.load(port: model.hosting?.snapshot?.port ?? defaultPort) }
    }

    private func content(_ now: Date) -> some View {
        VStack(spacing: 14) {
            if !model.hostingOn && model.info == nil {
                needsHosting
            } else if let i = model.info {
                switch effectiveState(i, now) {
                case .waiting, .inProgress: codeScreen(i, now)
                case .paired: paired(i)
                case .wrongCode: failure(icon: "exclamationmark.triangle.fill", tint: .orange, title: "Wrong code",
                                         text: "A wrong code was entered from \(i.peerAddress ?? "another Mac"). This code no longer works.")
                case .expired: failure(icon: "timer", tint: .secondary, title: "Code expired", text: "The code expired.")
                case .closed: failure(icon: "xmark", tint: .secondary, title: "Pairing stopped", text: "The pairing window was closed.")
                }
            } else if let e = model.error {
                failure(icon: "exclamationmark.triangle.fill", tint: .orange, title: "Couldn't pair", text: e)
            } else {
                header
                ProgressView().controlSize(.small).padding(.vertical, 30)
                HStack { Spacer(); Button("Cancel", action: close).keyboardShortcut(.cancelAction) }
            }
        }
        .padding(22)
    }

    private func effectiveState(_ i: PairingWindowInfo, _ now: Date) -> PairingWindowInfo.State {
        i.state == .waiting && now >= i.expires ? .expired : i.state
    }

    private var header: some View {
        VStack(spacing: 6) {
            PairingIcon(symbol: "link", tint: .accentColor)
            Text("Pair a new Mac").font(.system(size: 17, weight: .semibold))
        }
    }

    private func codeScreen(_ i: PairingWindowInfo, _ now: Date) -> some View {
        VStack(spacing: 14) {
            header
            CodeDisplay(code: i.code, dimmed: i.state == .inProgress)
            if i.state == .inProgress {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(i.peerAddress ?? "A Mac") is entering the code…").font(.system(size: 13))
                }
                .frame(minHeight: 34)
            } else {
                (Text("On the other Mac, open Remote, choose ") + Text(model.thisMacName).bold()
                 + Text(" under Pair a Mac (or Nearby or Tailscale in the menu bar), and type this code."))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.addresses.entries.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("To add this Mac by address, use one of these:")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                        ThisMacAddressRows(model: model.addresses)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
                }
            }
            HStack {
                Label("Expires in \(countdown(i.expires, now))", systemImage: "timer")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { model.cancel(); close() }.keyboardShortcut(.cancelAction)
            }
            .padding(.top, 4)
        }
    }

    private func paired(_ i: PairingWindowInfo) -> some View {
        let name = i.peerName ?? "the other Mac"
        return VStack(spacing: 14) {
            PairingIcon(symbol: i.peerKind.map { $0 == .unknown ? "checkmark" : $0.symbol } ?? "checkmark", tint: .green)
            VStack(spacing: 4) {
                Text("Paired with \(name).").font(.system(size: 17, weight: .semibold))
                Text(model.mayControl ? "\(name) can control this Mac." : "\(name) can't control this Mac until you allow it.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Toggle(isOn: $model.mayControl) { Text("\(name) can control this Mac") }
                .toggleStyle(RemoteSwitch())
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
            HStack {
                Spacer()
                Button("Done") { model.done(); close() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failure(icon: String, tint: Color, title: String, text: String) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                PairingIcon(symbol: icon, tint: tint)
                Text(title).font(.system(size: 17, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 13))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
            HStack {
                Spacer()
                Button("Close") { model.cancel(); close() }.keyboardShortcut(.cancelAction)
                Button("New Code") { model.open() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.opening)
            }
        }
    }

    private var needsHosting: some View {
        VStack(spacing: 14) {
            header
            Text("To pair, this Mac must allow control first. Turn on hosting, then a code appears here.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Turn On Hosting") { model.turnOnHosting() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func countdown(_ end: Date, _ now: Date) -> String {
        let t = max(0, Int(end.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// "482 913" in large type, in two groups of three.
struct CodeDisplay: View {
    let code: String
    var dimmed = false
    var body: some View {
        let d = Array(code)
        HStack(spacing: 18) {
            Text(String(d.prefix(3)))
            Text(String(d.dropFirst(3)))
        }
        .font(.system(size: 46, weight: .semibold, design: .rounded).monospacedDigit())
        .tracking(6)
        .textSelection(.enabled)
        .foregroundStyle(dimmed ? Color.secondary : Color.primary)
        .padding(.horizontal, 26)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.06)))
        .accessibilityLabel(code.map(String.init).joined(separator: " "))
    }
}

struct PairingIcon: View {
    let symbol: String
    let tint: Color
    var body: some View {
        ZStack {
            Circle().fill(tint.opacity(0.15))
            Image(systemName: symbol).font(.system(size: 20, weight: .semibold)).foregroundStyle(tint)
        }
        .frame(width: 46, height: 46)
    }
}
