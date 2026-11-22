import AppKit
import Combine
import SwiftUI
import Discovery
import HostServiceAPI
import Pairing
import Shared

/// The one menu bar item. A click opens a small panel, styled like Control Center, top to bottom: this Mac's hosting
/// (and who is controlling it), the outgoing session, paired Macs with one button per screen layout ("Both", "Left",
/// "Right"; each shows a small drawing of this Mac's screens), Nearby (Bonjour) and Tailscale Macs to pair with, and
/// the footer.

public struct MenuBarActions {
    var connect: (KnownMac, Mode, Int?) -> Void
    var disconnect: () -> Void
    var settings: (UUID?) -> Void
    var macSettings: (KnownMac) -> Void
    var addMac: () -> Void
    var pair: (KnownMac) -> Void
    var pairNewMac: () -> Void
    var setHosting: (Bool) -> Void
    var hostDisconnect: () -> Void
    var bringWindowsHere: () -> Void
    var openHostingSettings: () -> Void
    var quit: () -> Void
    public init(connect: @escaping (KnownMac, Mode, Int?) -> Void, disconnect: @escaping () -> Void,
                settings: @escaping (UUID?) -> Void, macSettings: @escaping (KnownMac) -> Void, addMac: @escaping () -> Void,
                pair: @escaping (KnownMac) -> Void, pairNewMac: @escaping () -> Void, setHosting: @escaping (Bool) -> Void,
                hostDisconnect: @escaping () -> Void, bringWindowsHere: @escaping () -> Void,
                openHostingSettings: @escaping () -> Void, quit: @escaping () -> Void) {
        self.connect = connect; self.disconnect = disconnect; self.settings = settings; self.macSettings = macSettings
        self.addMac = addMac; self.pair = pair; self.pairNewMac = pairNewMac; self.setHosting = setHosting
        self.hostDisconnect = hostDisconnect; self.bringWindowsHere = bringWindowsHere
        self.openHostingSettings = openHostingSettings; self.quit = quit
    }
    /// Does nothing: previews and screenshots.
    public static let none = MenuBarActions(connect: { _, _, _ in }, disconnect: {}, settings: { _ in }, macSettings: { _ in },
                                            addMac: {}, pair: { _ in }, pairNewMac: {}, setHosting: { _ in },
                                            hostDisconnect: {}, bringWindowsHere: {}, openHostingSettings: {}, quit: {})

    /// Every action runs `before` first (the panel closes itself).
    func wrapped(_ before: @escaping () -> Void) -> MenuBarActions {
        MenuBarActions(connect: { k, m, s in before(); connect(k, m, s) }, disconnect: { before(); disconnect() },
                       settings: { before(); settings($0) }, macSettings: { before(); macSettings($0) },
                       addMac: { before(); addMac() }, pair: { before(); pair($0) }, pairNewMac: { before(); pairNewMac() },
                       setHosting: setHosting,   // the switch keeps the panel open
                       hostDisconnect: hostDisconnect, bringWindowsHere: { before(); bringWindowsHere() },
                       openHostingSettings: { before(); openHostingSettings() }, quit: { before(); quit() })
    }
}

public struct ActiveSession: Equatable {
    public let mac: SavedMac
    public let since: Date
    /// The path when the session started (from the dialled address), refined by the session's pathInfo.
    public var path: PathKind?
    public var address: String?
    public var rttMs: Double?
    /// RTT above 40 ms for 5 s on a non-LAN path.
    public var slow = false
    public init(mac: SavedMac, since: Date, path: PathKind? = nil, address: String? = nil, rttMs: Double? = nil, slow: Bool = false) {
        self.mac = mac; self.since = since; self.path = path; self.address = address; self.rttMs = rttMs; self.slow = slow
    }
}

final class StatusPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

final class StatusPanelController: NSObject, NSWindowDelegate {
    private let item: NSStatusItem
    private let panel: StatusPanel
    private var hosting: NSHostingView<AnyView>!
    private var monitor: Any?
    private var sinks: Set<AnyCancellable> = []
    private var lastClosed = Date.distantPast
    var onWillShow: (() -> Void)?
    var onDidClose: (() -> Void)?
    /// Whether Esc / clicking the icon again should hand focus back to the previous app (no window of ours showing).
    var shouldHideOnDismiss: () -> Bool = { true }

    init(item: NSStatusItem, model: LauncherModel, actions inner: MenuBarActions) {
        self.item = item
        // Non-activating: opening the panel must not activate the app. Activating it switches away from a
        // full-screen Space (the panel then never shows there); a non-activating panel can still become key.
        panel = StatusPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        // Every action closes the panel first.
        var actions = inner.wrapped { [weak self] in self?.close() }
        // Activate only now, so this app may hand the foreground to the session process it starts.
        actions.connect = { [weak self] k, mode, s in self?.close(); NSApp.activate(ignoringOtherApps: true); inner.connect(k, mode, s) }
        hosting = NSHostingView(rootView: AnyView(MenuBarPanel(model: model, actions: actions)))

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.close(restoreFocus: true) }
        let fx = NSVisualEffectView()
        fx.material = .popover
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.maskImage = Self.roundedMask(radius: 12)
        hosting.frame = fx.bounds
        hosting.autoresizingMask = [.width, .height]
        fx.addSubview(hosting)
        panel.contentView = fx

        if let b = item.button {
            b.target = self
            b.action = #selector(toggle)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        // Keep the top edge pinned under the icon when the content changes height (connect, hosting, discovery).
        let changes: [AnyPublisher<Void, Never>] = [model.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                                                    model.hosting.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                                                    model.directory.objectWillChange.map { _ in () }.eraseToAnyPublisher()]
        Publishers.MergeMany(changes)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in DispatchQueue.main.async { if self?.panel.isVisible == true { self?.place() } } }
            .store(in: &sinks)
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in self?.close() }
            .store(in: &sinks)
    }

    @objc func toggle() {
        if panel.isVisible { close(restoreFocus: true); return }
        // The click on the icon that dismissed the panel (via resign key) shouldn't reopen it.
        if Date().timeIntervalSince(lastClosed) < 0.25 { return }
        show()
    }

    func show() {
        onWillShow?()
        place()
        panel.makeKeyAndOrderFront(nil)
        item.button?.highlight(true)
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
    }

    func close(restoreFocus: Bool = false) {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        item.button?.highlight(false)
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        lastClosed = Date()
        // Give focus back to the app you were in, if we had taken it.
        if restoreFocus && NSApp.isActive && shouldHideOnDismiss() { NSApp.hide(nil) }
        onDidClose?()
    }

    func windowDidResignKey(_ n: Notification) { close() }

    private func place() {
        guard let b = item.button, let bw = b.window else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        let br = bw.convertToScreen(b.convert(b.bounds, to: nil))
        let vis = (bw.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let x = min(max(br.minX - 8, vis.minX + 6), vis.maxX - size.width - 6)
        let h = min(size.height, br.minY - 5 - vis.minY)
        panel.setFrame(NSRect(x: x, y: br.minY - 5 - h, width: size.width, height: h), display: true)
        panel.invalidateShadow()
    }

    private static func roundedMask(radius r: CGFloat) -> NSImage {
        let d = r * 2 + 1
        let img = NSImage(size: NSSize(width: d, height: d), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }
}

// MARK: - Views

struct LayoutOption: Identifiable {
    let id: String
    let label: String
    let mode: Mode
    let screen: Int?
    let lit: Set<Int>

    /// One "Both"/"All" button plus one per screen; a single "Connect" when there's only one screen.
    static func options(for screens: [LocalScreen]) -> [LayoutOption] {
        let all = Set(screens.map(\.id))
        guard screens.count > 1 else {
            return [LayoutOption(id: "one", label: "Connect", mode: .one, screen: screens.first?.id ?? 0, lit: all)]
        }
        var o = [LayoutOption(id: "all", label: screens.count > 2 ? "All" : "Both", mode: .all, screen: nil, lit: all)]
        for s in screens {
            o.append(LayoutOption(id: "s\(s.id)", label: s.side.isEmpty ? s.name : s.side, mode: .one, screen: s.id, lit: [s.id]))
        }
        return o
    }
}

func layoutLabel(_ mac: SavedMac, screens: [LocalScreen]) -> String {
    if mac.mode == .all || screens.count <= 1 { return screens.count > 2 ? "All screens" : screens.count == 2 ? "Both screens" : "Full screen" }
    let side = screens.first { $0.id == mac.screen }?.side ?? ""
    return side.isEmpty ? "One screen" : "\(side) screen"
}

public struct MenuBarPanel: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var hosting: HostingModel
    @ObservedObject var directory: PeerDirectory
    let actions: MenuBarActions
    /// Fixed time for screenshots; nil = now.
    let now: Date?
    public init(model: LauncherModel, actions: MenuBarActions, now: Date? = nil) {
        self.model = model; self.actions = actions; self.now = now
        _hosting = ObservedObject(wrappedValue: model.hosting)
        _directory = ObservedObject(wrappedValue: model.directory)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Remote").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(headline)
                    .font(.system(size: 11))
                    .foregroundStyle(hosting.controlledBy != nil ? Color.orange : Color.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)

            ThisMacSection(hosting: hosting, actions: actions, now: now, clientIcon: clientIcon)

            if let s = model.active {
                ConnectedCard(session: s, icon: model.known(for: s.mac)?.icon ?? .unknown,
                              label: layoutLabel(s.mac, screens: model.screens), disconnect: actions.disconnect)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
            } else if !model.status.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(model.status).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            Divider().padding(.horizontal, 14)

            SectionTitle("Paired Macs")
            let macs = directory.macs.filter { $0.isPaired || $0.status == .savedUnpaired }
            if macs.isEmpty {
                Text("Pair a Mac under Nearby or Tailscale to control it.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.bottom, 6)
            }
            ForEach(macs) { k in
                MacPanelRow(known: k, screens: model.screens, busy: model.active != nil, actions: actions)
            }

            let nearby = directory.macs.filter { $0.status == .nearby }
            if !nearby.isEmpty {
                Divider().padding(.horizontal, 14).padding(.top, 3)
                SectionTitle("Nearby")
                ForEach(nearby) { k in DiscoveredRow(known: k, actions: actions) }
            }
            let tailnet = directory.macs.filter { $0.status == .tailnet }
            if directory.tailscaleRunning && !tailnet.isEmpty {
                Divider().padding(.horizontal, 14).padding(.top, 3)
                SectionTitle("Tailscale")
                ForEach(tailnet) { k in DiscoveredRow(known: k, actions: actions) }
            }

            Divider().padding(.horizontal, 14).padding(.vertical, 5)
            PanelRow(title: "Pair a New Mac…", action: actions.pairNewMac)
            PanelRow(title: "Add Mac by Address…", action: actions.addMac)
            PanelRow(title: "Open Remote…") { actions.settings(nil) }
            PanelRow(title: "Quit Remote", action: actions.quit)
        }
        .padding(.bottom, 5)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The icon of the Mac controlling this one: the user's choice for it, else the kind its hello reported.
    private var clientIcon: MacKind? {
        guard let s = hosting.snapshot?.session else { return nil }
        let known = directory.macs.first { $0.id == s.peerDeviceID }
        return known?.record?.iconOverride ?? s.peerKind ?? known?.kind
    }

    private var headline: String {
        if hosting.controlledBy != nil { return "Being controlled" }
        return model.active == nil ? "Not connected" : "Connected"
    }
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }
}

/// This Mac: the hosting switch and its state; while someone controls this Mac, the host card with its actions.
struct ThisMacSection: View {
    @ObservedObject var hosting: HostingModel
    let actions: MenuBarActions
    let now: Date?
    var clientIcon: MacKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                ZStack {
                    Circle().fill(hosting.snapshot != nil ? Color.accentColor : Color.primary.opacity(0.08))
                    Image(systemName: "display")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(hosting.snapshot != nil ? Color.white : Color.secondary)
                }
                .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    ViewThatFits(in: .horizontal) {
                        Text("Allow this Mac to be controlled")
                        Text("Allow control of this Mac")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    status
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(get: { hosting.isOn }, set: { actions.setHosting($0) }))
                    .toggleStyle(RemoteSwitch())
                    .controlSize(.mini)
                    .labelsHidden()
                    .disabled(hosting.isDevAgent)
            }
            .padding(.horizontal, 14)

            if let snap = hosting.snapshot, snap.session != nil {
                VStack(spacing: 0) {
                    HostMenuCard(s: HostMenuState(snapshot: snap, now: now ?? Date(), clientKind: clientIcon))
                    HStack(spacing: 8) {
                        Button(action: actions.bringWindowsHere) {
                            Label("Bring Windows Here", systemImage: "macwindow.on.rectangle").frame(maxWidth: .infinity)
                        }
                        Button(action: actions.hostDisconnect) {
                            Text("Disconnect").frame(maxWidth: .infinity)
                        }
                    }
                    .controlSize(.small)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                }
            }
        }
        .padding(.bottom, 10)
    }

    @ViewBuilder private var status: some View {
        if let e = hosting.error {
            link(e, .orange, actions.openHostingSettings)
        } else {
            stateStatus
        }
    }

    @ViewBuilder private var stateStatus: some View {
        switch hosting.state {
        case .off: line("Off")
        case .requiresApproval: link("Allow Remote Host in Login Items →", .orange, actions.openHostingSettings)
        case .starting: line("Starting…")
        case .failed(let why): link(why, .orange, actions.openHostingSettings)
        case .on(let s), .devAgent(let s?): onStatus(s, dev: hosting.isDevAgent)
        case .devAgent(nil): line("Managed by the dev LaunchAgent")
        }
    }

    @ViewBuilder private func onStatus(_ s: HostStatusSnapshot, dev: Bool) -> some View {
        if !s.listening {
            link("Not listening on port \(s.port). Is another app using it?", .orange, actions.openHostingSettings)
        } else if let p = s.pairing, p.state == .waiting || p.state == .inProgress {
            link("Showing pairing code \(p.code.prefix(3)) \(p.code.dropFirst(3))", .accentColor, actions.pairNewMac)
        } else if !s.screenRecording {
            link("Needs Screen Recording permission →", .orange, actions.openHostingSettings)
        } else if !s.accessibility {
            link("Needs Accessibility permission →", .orange, actions.openHostingSettings)
        } else if let x = s.session {
            line("Controlled by \(x.peerName)")
        } else {
            // One line at the panel's width: "Waiting for a connection · 2 screens ready" wrapped.
            Text("\(dev ? "Dev agent · " : "")Waiting · \(s.virtualDisplays == 1 ? "1 screen" : "\(s.virtualDisplays) screens") ready")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
        }
    }

    private func line(_ t: String) -> some View {
        Text(t).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
    }

    private func link(_ t: String, _ c: Color, _ a: @escaping () -> Void) -> some View {
        Button(action: a) {
            Text(t).font(.system(size: 11)).foregroundStyle(c).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .buttonStyle(.plain)
    }
}

struct ConnectedCard: View {
    let session: ActiveSession
    let icon: MacKind
    let label: String
    let disconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    MacGlyph(symbol: icon.symbol)
                    Circle().fill(Color.green).frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(session.mac.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if let p = session.path, p != .manual { PathBadge(path: p) }
                    }
                    HStack(spacing: 4) {
                        Text(label)
                        Text("·")
                        Text(session.since, style: .timer).monospacedDigit()
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                Button("Disconnect", action: disconnect)
                    .controlSize(.small)
            }
            if session.slow, let r = session.rttMs {
                HStack(spacing: 4) {
                    Image(systemName: "tortoise.fill").font(.system(size: 9))
                    Text("Slow path (RTT \(Int(r.rounded())) ms). Lower the quality if the picture stutters.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .padding(.leading, 40)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
    }
}

struct MacGlyph: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 30, height: 30)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.08)))
    }
}

/// LAN, Tailnet, Relayed, or Offline, as a small capsule.
struct PathBadge: View {
    let text: String
    let color: Color
    let symbol: String?
    init(path: PathKind?) {
        switch path {
        case .lan?: text = "LAN"; color = .secondary; symbol = nil
        case .tailnetDirect?: text = "Tailnet"; color = .secondary; symbol = nil
        case .tailnetUnknown?: text = "Tailnet"; color = .secondary; symbol = nil
        case .tailnetRelayed?: text = "Relayed"; color = .orange; symbol = "tortoise.fill"
        case .manual?: text = "Address"; color = .secondary; symbol = nil
        case nil: text = "Offline"; color = .secondary; symbol = nil
        }
    }
    init(known: KnownMac) { self.init(path: known.path) }

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.system(size: 8)) }
            Text(text).font(.system(size: 10, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(color.opacity(0.14)))
        .fixedSize()
    }
}

struct MacPanelRow: View {
    let known: KnownMac
    let screens: [LocalScreen]
    let busy: Bool
    let actions: MenuBarActions
    @State private var hover = false

    private var refused: Bool { known.record?.peerAllowsMe == false }
    private var unpaired: Bool { known.status == .savedUnpaired }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    MacGlyph(symbol: known.icon.symbol)
                    if known.online {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .offset(x: 2, y: 2)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(known.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        if (!unpaired || known.online) && known.path != .manual { PathBadge(known: known) }
                    }
                    subtitle
                }
                Spacer(minLength: 8)
                if unpaired && (known.deviceID != nil || !known.addresses.isEmpty) {
                    Button("Pair…") { actions.pair(known) }
                        .controlSize(.small)
                        .help("Pair with \(known.name) to connect to it")
                }
                Button { actions.macSettings(known) } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .opacity(hover ? 1 : 0.5)
                .help("Settings for \(known.name)")
            }
            if !refused {
                HStack(spacing: 6) {
                    ForEach(LayoutOption.options(for: screens)) { o in
                        LayoutTile(option: o, screens: screens, disabled: busy || unpaired || known.addresses.isEmpty) {
                            actions.connect(known, o.mode, o.screen)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .onHover { hover = $0 }
    }

    @ViewBuilder private var subtitle: some View {
        if refused {
            Text("Doesn't allow control").font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1)
        } else {
            Text(addressLine).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var addressLine: String {
        guard let a = known.addresses.first else { return "No address set" }
        return unpaired ? "\(ManualAddress.display(a)) · not paired" : ManualAddress.display(a)
    }
}

/// A Mac to pair with: Nearby (Bonjour) or Tailscale.
struct DiscoveredRow: View {
    let known: KnownMac
    let actions: MenuBarActions

    private var offline: Bool { known.path == nil }

    var body: some View {
        HStack(spacing: 10) {
            MacGlyph(symbol: known.icon.symbol)
            VStack(alignment: .leading, spacing: 1) {
                Text(known.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                detail
            }
            Spacer(minLength: 8)
            Group {
                if known.acceptingPairing {
                    Button("Pair…") { actions.pair(known) }.buttonStyle(.borderedProminent)
                } else {
                    Button("Pair…") { actions.pair(known) }.buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
            .disabled(offline)
        }
        .opacity(offline ? 0.5 : 1)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
    }

    @ViewBuilder private var detail: some View {
        if known.acceptingPairing {
            HStack(spacing: 4) {
                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                Text("Ready to pair").foregroundStyle(Color.accentColor)
            }
            .font(.system(size: 11, weight: .medium))
        } else if known.status == .tailnet {
            switch known.path {
            case .tailnetRelayed?:
                Label("Relayed via DERP", systemImage: "tortoise.fill").font(.system(size: 11)).foregroundStyle(.orange)
            case .tailnetDirect?:
                Text("Direct connection").font(.system(size: 11)).foregroundStyle(.secondary)
            case nil:
                Text("Offline").font(.system(size: 11)).foregroundStyle(.secondary)
            default:
                Text("Path unknown until connected").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        } else {
            Text(known.addresses.first.map(ManualAddress.display) ?? "").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct LayoutTile: View {
    let option: LayoutOption
    let screens: [LocalScreen]
    let disabled: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                MiniScreens(screens: screens, lit: option.lit).frame(height: 24)
                Text(option.label).font(.system(size: 11, weight: .medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hover && !disabled ? 0.11 : 0.05)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .onHover { hover = $0 }
        .help(option.mode == .all ? "Connect on all screens" : "Connect on the \(option.label.lowercased()) screen")
    }
}

/// This Mac's screen arrangement in miniature; the screens the remote will use are filled.
struct MiniScreens: View {
    let screens: [LocalScreen]   // sorted left to right
    let lit: Set<Int>

    var body: some View {
        Canvas { ctx, size in
            guard !screens.isEmpty else { return }
            let u = screens.map(\.frame).reduce(CGRect.null) { $0.union($1) }
            let gap: CGFloat = 3, n = CGFloat(screens.count)
            let s = min((size.width - gap * (n - 1)) / u.width, size.height / u.height)
            let x0 = (size.width - (u.width * s + gap * (n - 1))) / 2
            let y0 = (size.height - u.height * s) / 2
            for (k, scr) in screens.enumerated() {
                let f = scr.frame
                let r = CGRect(x: x0 + (f.minX - u.minX) * s + CGFloat(k) * gap, y: y0 + (u.maxY - f.maxY) * s,
                               width: f.width * s, height: f.height * s).insetBy(dx: 0.5, dy: 0.5)
                let p = Path(roundedRect: r, cornerRadius: 2.5, style: .continuous)
                if lit.contains(scr.id) {
                    ctx.fill(p, with: .color(.accentColor))
                } else {
                    ctx.stroke(p, with: .color(.secondary.opacity(0.7)), lineWidth: 1)
                }
            }
        }
    }
}

struct PanelRow: View {
    let title: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 13))
                Spacer()
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(hover ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, 5)
    }
}
