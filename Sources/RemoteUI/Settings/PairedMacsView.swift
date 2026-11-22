import SwiftUI
import Discovery
import Pairing
import Shared

/// Settings › Paired Macs: each pairing, whether it may control this Mac, Unpair, and details.
public struct PairedMacsView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var directory: PeerDirectory
    let actions: LauncherWindowActions
    @State private var unpairing: PairRecord?
    @State private var busy: Set<String> = []

    public init(model: LauncherModel, directory: PeerDirectory, actions: LauncherWindowActions) {
        self.model = model; self.directory = directory; self.actions = actions
    }

    private var paired: [KnownMac] { directory.macs.filter(\.isPaired) }

    public var body: some View {
        Form {
            Section {
                if paired.isEmpty {
                    Text("No paired Macs yet. Pair a Mac to control it, or to let it control this Mac.")
                        .foregroundStyle(.secondary)
                }
                ForEach(paired) { k in
                    if let r = k.record {
                        PairedRow(known: k, record: r, busy: busy.contains(r.peerDeviceID),
                                  setMayControl: { model.setMayControl(r.peerDeviceID, $0) },
                                  setIcon: { model.setIcon(r.peerDeviceID, $0) },
                                  unpair: { unpairing = r })
                    }
                }
            } header: {
                Text("Paired Macs")
            } footer: {
                Text("“Can control this Mac” lets that Mac connect while hosting is on. Turning it off ends its session.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("Pair a New Mac…", action: actions.pairNewMac)
                    Button("Add Mac by Address…", action: actions.addMac)
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .alert(unpairing.map { "Unpair \($0.peerName)?" } ?? "", isPresented: Binding(get: { unpairing != nil }, set: { if !$0 { unpairing = nil } }),
               presenting: unpairing) { r in
            Button("Unpair", role: .destructive) {
                busy.insert(r.peerDeviceID)
                Task { @MainActor in
                    await model.unpair(r)
                    busy.remove(r.peerDeviceID)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            Text("\(r.peerName) will no longer be able to control this Mac, and this Mac won't be able to control \(r.peerName).")
        }
    }
}

struct PairedRow: View {
    let known: KnownMac
    let record: PairRecord
    let busy: Bool
    let setMayControl: (Bool) -> Void
    let setIcon: (MacKind?) -> Void
    let unpair: () -> Void
    @State private var details = false
    @State private var iconPicker = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                Button { iconPicker.toggle() } label: {
                    Image(systemName: known.icon.symbol)
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Change the icon for \(record.peerName)")
                .popover(isPresented: $iconPicker, arrowEdge: .bottom) {
                    MacIconPicker(name: record.peerName, detected: known.kind, selection: record.iconOverride) {
                        setIcon($0); iconPicker = false
                    }
                }
                if known.online {
                    Circle().fill(Color.green).frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(record.peerName).font(.system(size: 13, weight: .semibold))
                    if known.path != .manual { PathBadge(known: known) }
                }
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                if record.peerAllowsMe == false {
                    Text("Doesn't allow this Mac to control it").font(.system(size: 11)).foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 8)
            Text("Can control this Mac").font(.system(size: 12)).foregroundStyle(.secondary).fixedSize()
            // An empty label: the still renderer's switch draws its label even when hidden, and the text sits beside it.
            Toggle("", isOn: Binding(get: { record.peerMayControlMe }, set: setMayControl))
                .toggleStyle(RemoteSwitch())
                .controlSize(.small)
                .labelsHidden()
                .accessibilityLabel("Can control this Mac")
            Button { details.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless)
                .help("Details")
                .popover(isPresented: $details, arrowEdge: .bottom) { PairDetails(known: known, record: record) }
            if busy {
                ProgressView().controlSize(.small).frame(width: 64)
            } else {
                Button("Unpair…", action: unpair)
            }
        }
        .padding(.vertical, 3)
    }

    private var subtitle: String {
        var parts = ["Paired \(record.pairedAt.formatted(.relative(presentation: .named)))"]
        if let l = record.lastConnected { parts.append("used \(l.formatted(.relative(presentation: .named)))") }
        return parts.joined(separator: " · ")
    }
}

struct PairDetails: View {
    let known: KnownMac
    let record: PairRecord
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(record.peerName).font(.headline)
            LabeledContent("Device ID") { Text(record.peerDeviceID).font(.system(size: 11, design: .monospaced)).textSelection(.enabled) }
            LabeledContent("Type") { Text(known.kind.displayName) }
            if let m = record.peerModel { LabeledContent("Model") { Text(m) } }
            LabeledContent("Paired") { Text(record.pairedAt.formatted(date: .abbreviated, time: .shortened)) }
            LabeledContent("Path") { Text(known.path.map(pathLabel) ?? "Not seen right now") }
            Divider()
            Text("Addresses, in the order Remote tries them").font(.system(size: 11)).foregroundStyle(.secondary)
            ForEach(known.addresses, id: \.self) { a in
                Text("\(a.kind.rawValue)  \(ManualAddress.display(a))").font(.system(size: 11, design: .monospaced))
            }
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
    }
}
