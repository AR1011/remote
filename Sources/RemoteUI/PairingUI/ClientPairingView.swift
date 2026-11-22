import SwiftUI
import Discovery
import Pairing
import Shared

/// The Mac that types the code ("Pair with <name>"), from Pair… on a Nearby or Tailscale row, or Add Mac by address.
public final class ClientPairingModel: ObservableObject {
    public enum Phase: Equatable { case entering, pairing, success(PairRecord), failure(PairingError) }
    @Published public var code = ""
    @Published public var phase: Phase = .entering
    /// "Also allow <name> to control this Mac" on the success screen (off by default; shown only if this Mac hosts).
    @Published public var alsoAllow = false
    public let name: String
    /// The target's icon, as its row showed it (unknown for a Tailscale peer or an address).
    public let kind: MacKind
    public let addresses: [PeerAddress]
    public let canHost: Bool
    let target: KnownMac?
    let services: RemoteServices?
    var onPaired: ((PairRecord, PeerAddress) -> Void)?
    var onDone: ((PairRecord, Bool) -> Void)?
    private var task: Task<Void, Never>?
    static let limit: TimeInterval = 30

    init(target: KnownMac, services: RemoteServices, canHost: Bool) {
        self.target = target; self.services = services; self.canHost = canHost
        name = target.name; addresses = target.addresses; kind = target.icon
    }

    /// A still model for previews and screenshots.
    public init(name: String, code: String = "", phase: Phase = .entering, canHost: Bool = true, kind: MacKind = .unknown) {
        self.name = name; self.code = code; self.phase = phase; self.canHost = canHost; self.kind = kind
        addresses = []; target = nil; services = nil
    }

    /// Keeps digits only, at most six (typing and pasting "482 913" both work).
    func setCode(_ typed: String) {
        let d = String(typed.filter(\.isASCII).filter(\.isNumber).prefix(6))
        // Publish even when the filtered value is unchanged (a 7th digit, a letter): the field then reads the
        // model again instead of keeping the rejected character.
        if d != code { code = d } else { objectWillChange.send() }
    }

    public func submit() {
        guard code.count == 6, phase == .entering, let services else { return }
        phase = .pairing
        let code = self.code, addrs = addresses
        task = Task { @MainActor [weak self] in
            do {
                guard !addrs.isEmpty else { throw PairingError.unreachable("no address") }
                let (r, a) = try await services.pairing.pairFirst(addrs, code: code, me: services.me, store: services.store,
                                                                   limit: Self.limit)
                guard let self else { return }
                self.phase = .success(r)
                self.onPaired?(r, a)
            } catch is CancellationError {
            } catch let e as PairingError {
                self?.phase = .failure(e)
            } catch {
                self?.phase = .failure(.protocolError(error.localizedDescription))
            }
        }
    }

    func retry() { task?.cancel(); code = ""; phase = .entering }
    func cancel() { task?.cancel() }
    func done() { if case let .success(r) = phase { onDone?(r, canHost && alsoAllow) } }
    /// The window closed with its title-bar button: Done on the success screen, else Cancel.
    func windowClosed() { if case .success = phase { done() } else { cancel() } }

    /// Each failure in one sentence.
    func message(_ e: PairingError) -> String {
        switch e {
        case .wrongCode: return "That code isn't right, and it no longer works. Ask for a new code on \(name)."
        case .notPairing: return "\(name) isn't showing a code. On \(name), choose Pair a New Mac in Remote's menu."
        case .busy: return "\(name) is pairing with another Mac. Try again in a moment."
        case .expired: return "The code expired. Ask for a new code on \(name)."
        case .version: return "\(name) runs a different version of Remote. Update Remote on both Macs."
        case .unreachable: return "Couldn't reach \(name). Check that it's on and allows control, and that both Macs are on the same network or tailnet."
        case .timeout: return "\(name) didn't answer within 30 seconds."
        case .protocolError(let s): return "Pairing with \(name) failed: \(s)."
        case .alreadyPaired(let old):
            return "This Mac is already paired with a Mac that has the same ID, “\(old)”. Pairing never replaces a pairing: to pair again, unpair “\(old)” in Settings › Paired Macs first."
        case .peerHasPairing:
            return "\(name) is already paired with this Mac. To pair again, on \(name) unpair this Mac in Settings › Paired Macs, then try again."
        }
    }
}

public struct ClientPairingView: View {
    @ObservedObject var model: ClientPairingModel
    let close: () -> Void
    @FocusState private var focused: Bool
    public init(model: ClientPairingModel, close: @escaping () -> Void) { self.model = model; self.close = close }

    public var body: some View {
        VStack(spacing: 14) {
            switch model.phase {
            case .entering, .pairing: entry
            case .success: success
            case .failure(let e): failure(e)
            }
        }
        .padding(22)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var entry: some View {
        let pairing = model.phase == .pairing
        return VStack(spacing: 14) {
            VStack(spacing: 6) {
                PairingIcon(symbol: model.kind == .unknown ? "link" : model.kind.symbol, tint: .accentColor)
                Text("Pair with \(model.name)").font(.system(size: 17, weight: .semibold))
            }
            ZStack {
                DigitBoxes(code: model.code, active: focused && !pairing)
                // One invisible field takes the typing and pasting; the boxes only draw it.
                TextField("", text: Binding(get: { model.code }, set: { model.setCode($0) }))
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .opacity(0.02)
                    .onSubmit { model.submit() }
                    .disabled(pairing)
                    .accessibilityLabel("Pairing code")
            }
            .frame(height: 54)
            .onAppear { focused = true }
            if pairing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Pairing…").font(.system(size: 13))
                }
                .frame(minHeight: 34)
            } else {
                (Text("On \(model.name), choose ") + Text("Pair a New Mac").bold() + Text(" in Remote's menu, then type the code it shows."))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 34)
            }
            HStack {
                Spacer()
                Button("Cancel") { model.cancel(); close() }.keyboardShortcut(.cancelAction)
                Button("Pair") { model.submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.code.count < 6 || pairing)
            }
        }
    }

    /// The paired Mac's kind: what it sent while pairing, else what its row showed.
    private var pairedKind: MacKind {
        if case let .success(r) = model.phase, r.kind != .unknown { return r.kind }
        return model.kind
    }

    private var success: some View {
        VStack(spacing: 14) {
            PairingIcon(symbol: pairedKind == .unknown ? "checkmark" : pairedKind.symbol, tint: .green)
            VStack(spacing: 4) {
                Text("Paired").font(.system(size: 17, weight: .semibold))
                Text("You can now control \(model.name).").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            if model.canHost {
                Toggle(isOn: $model.alsoAllow) { Text("Also allow \(model.name) to control this Mac") }
                    .toggleStyle(RemoteSwitch())
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
            }
            HStack {
                Spacer()
                Button("Done") { model.done(); close() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failure(_ e: PairingError) -> some View {
        VStack(spacing: 14) {
            PairingIcon(symbol: e == .wrongCode ? "xmark" : "exclamationmark.triangle.fill", tint: e == .wrongCode ? .red : .orange)
            Text(e == .wrongCode ? "Wrong code" : "Couldn't pair").font(.system(size: 17, weight: .semibold))
            Text(model.message(e))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 330)
            HStack {
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                Button(e == .wrongCode || e == .expired ? "Enter New Code" : "Try Again") { model.retry() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// Six boxes in two groups of three; the next empty box is outlined while the field has focus.
struct DigitBoxes: View {
    let code: String
    let active: Bool
    var body: some View {
        let d = Array(code)
        HStack(spacing: 8) {
            ForEach(0..<6, id: \.self) { i in
                let current = active && i == min(d.count, 5) && d.count < 6
                Text(i < d.count ? String(d[i]) : "")
                    .font(.system(size: 26, weight: .semibold, design: .rounded).monospacedDigit())
                    .frame(width: 42, height: 52)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(current ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: current ? 2 : 1))
                    .padding(.leading, i == 3 ? 12 : 0)
            }
        }
    }
}

/// "Add Mac by address…": a manual address (IP, IPv6, hostname or MagicDNS name, optional :port), then pair.
struct AddByAddressView: View {
    @State var name = ""
    @State var address = ""
    let pair: (String, PeerAddress) -> Void
    let close: () -> Void

    private var parsed: PeerAddress? { ManualAddress.parse(address) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                PairingIcon(symbol: "network", tint: .accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add a Mac by address").font(.system(size: 17, weight: .semibold))
                    Text("For a Mac that isn't listed under Nearby or Tailscale.").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Form {
                TextField("Address", text: $address, prompt: Text("192.168.1.20, studio.local or studio.tail1234.ts.net"))
                TextField("Name", text: $name, prompt: Text("Optional"))
            }
            .formStyle(.columns)
            Text("Add :port if Remote listens on another port than \(String(defaultPort)).")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Pair…") { if let p = parsed { pair(name, p) } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(parsed == nil)
            }
        }
        .padding(22)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
