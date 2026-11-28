import AppKit
import Combine
import SwiftUI
import Discovery
import HostServiceAPI
import Pairing
import Shared

/// The window you get when RClient is opened normally (no arguments): a list of saved Macs, each with its own screen
/// and stream settings, and a Connect button. The session runs as a second RClient process with the usual command-line
/// flags (same binary, so the same Accessibility permission); when it ends (Ctrl+Opt+Shift+Q or disconnect) this
/// window comes back. Only a paired Mac can connect: the session gets `--pair <device ID>` and reads the key from the
/// pair store itself.

// MARK: - Model

public enum Mode: String, Codable { case one, all }
public enum CursorMode: String, Codable { case local, remote }

public struct SavedMac: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var name = "My Mac"
    public var host = ""                   // the manual address (IP, hostname or MagicDNS name)
    public var port = Int(defaultPort)
    public var mode = Mode.all
    public var screen = 0                  // NSScreen index for one-screen mode
    public var capture = true
    public var bitrate = 0                 // Mbps per display; 0 = automatic, chosen by the path when a session starts
    public var frameRate = 0               // 0 = match the local display, else a cap
    public var codec = "hevc"
    public var cursor = CursorMode.local
    public var showStats = false
    /// How frames reach the screen: nil = Metal without vsync (default, lowest latency), "metal-sync", "avsb".
    /// Optional so Macs saved before this setting existed still decode.
    public var presenter: String?
    /// The pair record (peer device ID) this Mac connects with; nil = not paired, so it can't connect.
    /// Optional, like `presenter`, so Macs saved before pairing still decode.
    public var pairID: String?
    /// Addresses learned for this Mac (Bonjour, tailnet, manual).
    public var addresses: [PeerAddress]?
    public init() {}
}

public struct LocalScreen: Identifiable, Equatable {
    public let id: Int           // index in NSScreen.screens (what --screens expects)
    public let frame: CGRect     // global points, origin bottom-left
    public let name: String
    public let side: String
    public let resolution: String
    public init(id: Int, frame: CGRect, name: String, side: String, resolution: String) {
        self.id = id; self.frame = frame; self.name = name; self.side = side; self.resolution = resolution
    }
}

/// The launcher window's sidebar.
public enum SidebarItem: Hashable { case hosting, paired, mac(UUID) }

public final class LauncherModel: ObservableObject {
    @Published public var macs: [SavedMac] { didSet { save(); syncDirectory() } }
    @Published var selectedID: UUID? { didSet { UserDefaults.standard.set(selectedID?.uuidString, forKey: "selectedMac") } }
    @Published public var sidebar: SidebarItem? {
        didSet { if case let .mac(id)? = sidebar, selectedID != id { selectedID = id } }
    }
    @Published public var screens: [LocalScreen] = []
    @Published public var status = ""
    @Published var running = false
    @Published public var active: ActiveSession?
    @Published var editing: SavedMac?

    public let services: RemoteServices
    /// This Mac's addresses, for Hosting and the pairing window. Made-up ones with fake services (screenshots).
    lazy var thisMacAddresses: ThisMacAddresses = services.isFake
        ? ThisMacAddresses(fixed: [("MacBook-Pro.local", "Local network"), ("192.168.1.24", "Local network"),
                                   ("macbook-pro.example-tail.ts.net", "Tailscale"), ("100.101.7.12", "Tailscale")])
        : ThisMacAddresses(localHostName: services.me.localHostName, tailscale: services.tailscale)
    public let hosting: HostingModel
    public let directory: PeerDirectory
    private var storeToken: AnyObject?

    public init(services: RemoteServices) {
        self.services = services
        hosting = HostingModel(service: services.host, fake: services.isFake)
        directory = PeerDirectory(store: services.store, tailscale: services.tailscale, bonjour: services.makeBonjour(),
                                  selfID: services.me.deviceID)
        let d = UserDefaults.standard
        if let data = d.data(forKey: "macs"), let list = try? JSONDecoder().decode([SavedMac].self, from: data) {
            macs = list
        } else if let old = d.string(forKey: "host"), !old.isEmpty {
            // First run after the single-host version: one entry from its settings.
            var m = SavedMac()
            m.host = old
            m.bitrate = 60
            m.mode = Mode(rawValue: d.string(forKey: "mode") ?? "") ?? .all
            m.screen = d.object(forKey: "screen") as? Int ?? 0
            m.capture = d.object(forKey: "capture") as? Bool ?? true
            macs = [m]
        } else {
            macs = []   // first run: pair a Mac, or add one by address
        }
        let sel = d.string(forKey: "selectedMac").flatMap(UUID.init(uuidString:))
        selectedID = macs.contains { $0.id == sel } ? sel : macs.first?.id
        sidebar = selectedID.map { .mac($0) } ?? .hosting
        refreshScreens()
        syncDirectory()
        directory.reloadRecords()
        storeToken = services.observeStore { [weak self] in self?.directory.reloadRecords() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(macs) { UserDefaults.standard.set(data, forKey: "macs") }
    }

    private func syncDirectory() {
        directory.savedMacs = macs.map {
            SavedMacHint(id: $0.id.uuidString, name: $0.name, host: $0.host, port: UInt16(clamping: $0.port), pairID: $0.pairID)
        }
    }

    var selectedIndex: Int? { macs.firstIndex { $0.id == selectedID } }

    public func refreshScreens() {
        let all = NSScreen.screens
        let order = all.indices.sorted { all[$0].frame.minX < all[$1].frame.minX }
        screens = order.enumerated().map { pos, i in
            let s = all[i]
            let side = order.count == 1 ? "" : pos == 0 ? "Left" : pos == order.count - 1 ? "Right" : "Middle"
            let name = s.localizedName.replacingOccurrences(of: #" \(\d+\)$"#, with: "", options: .regularExpression)
            let px = "\(Int(s.frame.width * s.backingScaleFactor))×\(Int(s.frame.height * s.backingScaleFactor))"
            return LocalScreen(id: i, frame: s.frame, name: name, side: side,
                               resolution: "\(px) · \(s.maximumFramesPerSecond) Hz")
        }
    }

    var maxLocalHz: Int { NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60 }

    func commitEdit(_ m: SavedMac) {
        if let i = macs.firstIndex(where: { $0.id == m.id }) { macs[i] = m } else { macs.append(m) }
        select(m.id)
        editing = nil
    }

    func select(_ id: UUID) {
        selectedID = id
        sidebar = .mac(id)
    }

    func delete(_ id: UUID) {
        macs.removeAll { $0.id == id }
        if selectedID == id { selectedID = macs.first?.id; sidebar = selectedID.map { .mac($0) } ?? .hosting }
        editing = nil
    }

    func duplicate(_ id: UUID) {
        guard let m = macs.first(where: { $0.id == id }) else { return }
        var c = m
        c.id = UUID(); c.name += " copy"
        macs.append(c)
        select(c.id)
    }

    // MARK: known Macs (paired, nearby, tailnet) ↔ saved Macs

    /// The Macs for the "Macs" list: paired ones, and saved ones that aren't paired (they offer Pair…).
    var controllable: [KnownMac] { directory.macs.filter { $0.isPaired || $0.status == .savedUnpaired } }
    var nearby: [KnownMac] { directory.macs.filter { $0.status == .nearby } }
    var tailnet: [KnownMac] { directory.macs.filter { $0.status == .tailnet } }
    var pairRecords: [PairRecord] { directory.macs.compactMap(\.record) }

    func saved(for k: KnownMac) -> SavedMac? {
        if let s = k.savedID, let m = macs.first(where: { $0.id.uuidString == s }) { return m }
        if let r = k.record { return macs.first { $0.pairID == r.peerDeviceID } }
        return nil
    }

    func known(for m: SavedMac) -> KnownMac? {
        directory.macs.first { $0.savedID == m.id.uuidString } ?? m.pairID.flatMap { id in directory.macs.first { $0.id == id } }
    }

    /// The SavedMac that holds this Mac's settings, created (automatic quality) if there is none yet.
    @discardableResult
    func ensureSaved(_ k: KnownMac) -> SavedMac {
        if let m = saved(for: k) { return m }
        var m = SavedMac()
        m.name = k.name
        m.pairID = k.record?.peerDeviceID
        m.addresses = k.addresses
        m.host = k.addresses.first { $0.kind == .manual }?.host ?? ""
        macs.append(m)
        return m
    }

    /// After pairing from the typing side: link the SavedMac it came from (or one with the same host), else create one
    /// with automatic quality; then select it.
    func linkPaired(_ r: PairRecord, from k: KnownMac?, address: PeerAddress) {
        var target = k.flatMap { saved(for: $0) } ?? macs.first { $0.pairID == nil && sameHost($0.host, address.host) }
        if target == nil {
            var m = SavedMac()
            if address.kind == .manual { m.host = address.host; m.port = Int(address.port) }
            target = m
        }
        guard var m = target else { return }
        m.pairID = r.peerDeviceID
        m.name = r.peerName
        var addrs = m.addresses ?? []
        if !addrs.contains(address) { addrs.insert(address, at: 0) }
        m.addresses = addrs
        if let i = macs.firstIndex(where: { $0.id == m.id }) { macs[i] = m } else { macs.append(m) }
        select(m.id)
        directory.reloadRecords()
    }

    /// The icon for a paired Mac, on this Mac only; nil = automatic (the detected kind).
    func setIcon(_ peerID: String, _ kind: MacKind?) {
        try? services.store.update(peerID) { $0.iconOverride = kind }
        directory.reloadRecords()
    }

    func setMayControl(_ peerID: String, _ on: Bool) {
        try? services.store.update(peerID) { $0.peerMayControlMe = on }
        directory.reloadRecords()
    }

    /// Best-effort unpair notify to the peer (5 s deadline), then the local record and key go, whatever the outcome.
    /// A SavedMac linked to it stays, not paired, with its settings: pair it again to connect.
    func unpair(_ r: PairRecord) async {
        await services.pairing.unpair(r, me: services.me, store: services.store)
        await MainActor.run {
            for i in macs.indices where macs[i].pairID == r.peerDeviceID { macs[i].pairID = nil }
            directory.reloadRecords()
        }
    }

    /// What a finished session taught us about the peer (shown as "Doesn't allow control", "last seen").
    func noteSession(_ peerID: String, address: PeerAddress?, allowed: Bool?) {
        try? services.store.update(peerID) { r in
            if let allowed { r.peerAllowsMe = allowed }
            if allowed == true { r.lastConnected = Date(); if let address { r.lastAddress = address } }
        }
        directory.reloadRecords()
    }
}

func sameHost(_ a: String, _ b: String) -> Bool {
    func n(_ s: String) -> String {
        var h = s.trimmingCharacters(in: .whitespaces).lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        return h
    }
    return !n(a).isEmpty && n(a) == n(b)
}

// MARK: - App delegate / session runner

/// Path-aware defaults (docs/USAGE.md, "Session options"), used when a Mac's quality is Automatic.
enum PathDefaults {
    static func path(for a: PeerAddress, known: KnownMac?) -> PathKind {
        let tailnetPath: PathKind? = known?.path.flatMap { [.tailnetDirect, .tailnetRelayed, .tailnetUnknown].contains($0) ? $0 : nil }
        switch a.kind {
        case .bonjour: return .lan
        case .tailnet: return tailnetPath ?? .tailnetUnknown
        case .manual:
            if isTailnetAddress(a.host) { return tailnetPath ?? .tailnetUnknown }
            return isLANAddress(a.host) ? .lan : .manual
        }
    }
    /// LAN 60 Mbps, tailnet direct 30, relayed or unknown non-LAN 10.
    static func bitrate(_ p: PathKind) -> Int {
        switch p {
        case .lan: return 60
        case .tailnetDirect: return 30
        case .tailnetRelayed, .tailnetUnknown, .manual: return 10
        }
    }
    /// Relayed or unknown non-LAN paths are capped at 60 Hz.
    static func hzCap(_ p: PathKind) -> Int? { p == .lan || p == .tailnetDirect ? nil : 60 }
}

/// The menu bar icon: accent while this Mac controls another, with an orange dot while this Mac is being controlled
/// (the visible security indicator).
enum StatusIcon {
    static func image(outgoing: Bool, controlled: Bool) -> NSImage? {
        guard let base = NSImage(systemSymbolName: "display.2", accessibilityDescription: "Remote") else { return nil }
        if !controlled {
            return outgoing ? base.withSymbolConfiguration(.init(paletteColors: [.controlAccentColor])) : base
        }
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { r in
            let s = base.size
            let rect = NSRect(x: (r.width - s.width) / 2 - 1, y: (r.height - s.height) / 2, width: s.width, height: s.height)
            // Tint the template symbol with the menu bar's label colour, resolved when drawn.
            let tinted = NSImage(size: s, flipped: false) { rr in
                base.draw(in: rr)
                (outgoing ? NSColor.controlAccentColor : NSColor.labelColor).set()
                rr.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: rect)
            let dot = NSRect(x: r.maxX - 8, y: r.maxY - 8, width: 7, height: 7)
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        img.isTemplate = false
        img.accessibilityDescription = "Remote: this Mac is being controlled"
        return img
    }
}

public final class Launcher: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var model: LauncherModel!
    private var session: Process?
    private var statusItem: NSStatusItem!
    private var statusPanel: StatusPanelController!
    private var windows: [String: NSWindow] = [:]
    /// What closing a small window with its title-bar button does (cancel the pairing, …), by key.
    private var closeActions: [String: () -> Void] = [:]
    private var sinks: Set<AnyCancellable> = []
    private var panelVisible = false
    private var logTimer: Timer?

    /// The Mac being dialled: its addresses in order, and which one this attempt uses.
    private struct Dial {
        var mac: SavedMac
        var known: KnownMac?
        var addresses: [PeerAddress]
        var index: Int
        var fromMenu: Bool
        var started = Date()
        var logStart = 0
        /// unpaired/badKey from an address that isn't the record's last good one (it may be a stray or forged advert).
        var refusal: Int32?
        var address: PeerAddress { addresses[index] }
        /// The host's device ID: the session's --pair.
        var pairID: String
    }
    private var dial: Dial?
    private static let logPath = NSHomeDirectory() + "/Library/Logs/rclient.log"
    public override init() { super.init() }

    /// One UI per state dir: a second launch shows the first one's window and exits.
    private static let showNotification = Notification.Name("dev.remote.ui.show")
    private var instanceLock: Int32 = -1
    private func claimSingleInstance() -> Bool {
        let path = HostPaths.file("ui.lock").path
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { log("launcher: cannot open \(path); no single-instance check"); return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            log("launcher: another Remote is running; showing it instead")
            DistributedNotificationCenter.default().postNotificationName(Self.showNotification, object: path,
                                                                         userInfo: nil, deliverImmediately: true)
            return false
        }
        instanceLock = fd   // held until exit
        DistributedNotificationCenter.default().addObserver(forName: Self.showNotification, object: path, queue: .main) { [weak self] _ in
            self?.showWindow()
        }
        return true
    }

    public func applicationDidFinishLaunching(_ n: Notification) {
        guard claimSingleInstance() else { exit(0) }
        model = LauncherModel(services: .fromEnvironment())
        let root = LauncherView(model: model, hosting: model.hosting, directory: model.directory,
                                connect: { [weak self] in self?.start() },
                                actions: windowActions())
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 790),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Remote"
        window.titlebarAppearsTransparent = true
        window.contentView = NSHostingView(rootView: root)
        window.contentMinSize = NSSize(width: 760, height: 640)
        window.delegate = self
        window.isReleasedWhenClosed = false
        if !window.setFrameUsingName("RemoteLauncher") { window.center() }
        window.setFrameAutosaveName("RemoteLauncher")
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { [weak self] _ in self?.model.refreshScreens() }
        NSApp.activate(ignoringOtherApps: true)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        statusPanel = StatusPanelController(item: statusItem, model: model, actions: MenuBarActions(
            connect: { [weak self] k, mode, screen in self?.menuConnect(k, mode: mode, screen: screen) },
            disconnect: { [weak self] in self?.disconnect() },
            settings: { [weak self] id in
                if let id { self?.model.select(id) }
                self?.showWindow()
            },
            macSettings: { [weak self] k in
                guard let self else { return }
                self.model.select(self.model.ensureSaved(k).id)
                self.showWindow()
            },
            addMac: { [weak self] in self?.showAddByAddress() },
            pair: { [weak self] k in self?.showClientPairing(k) },
            pairNewMac: { [weak self] in self?.showHostPairing() },
            setHosting: { [weak self] on in self?.setHosting(on) },
            hostDisconnect: { [weak self] in self?.model.hosting.service.disconnectSession() },
            bringWindowsHere: { [weak self] in self?.model.hosting.service.bringWindowsHere() },
            openHostingSettings: { [weak self] in self?.model.sidebar = .hosting; self?.showWindow() },
            quit: { [weak self] in self?.quit() }))
        statusPanel.onWillShow = { [weak self] in
            self?.model.refreshScreens()
            self?.panelVisible = true
            self?.updateDiscovery()
        }
        statusPanel.onDidClose = { [weak self] in self?.panelVisible = false; self?.updateDiscovery() }
        statusPanel.shouldHideOnDismiss = { [weak self] in self?.window.isVisible != true }
        model.hosting.$state.combineLatest(model.$active).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &sinks)
        updateDiscovery()
        #if DEBUG
        if let p = ProcessInfo.processInfo.environment["RCLIENT_PREVIEW_PANEL"] {   // for manual checks with fakes
            if p == "connected", let m = model.macs.first {
                model.active = ActiveSession(mac: m, since: Date().addingTimeInterval(-754))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.statusPanel.show() }
        }
        #endif
    }

    private func windowActions() -> LauncherWindowActions {
        LauncherWindowActions(
            addMac: { [weak self] in self?.showAddByAddress() },
            pair: { [weak self] k in self?.showClientPairing(k) },
            pairNewMac: { [weak self] in self?.showHostPairing() })
    }

    private func updateIcon() {
        statusItem?.button?.image = StatusIcon.image(outgoing: model.active != nil, controlled: model.hosting.controlledBy != nil)
        statusItem?.button?.toolTip = model.hosting.controlledBy.map { "Remote: \($0.peerName) is controlling this Mac" } ?? "Remote"
    }

    /// Bonjour and the Tailscale poll run only while the panel or the window is visible.
    private func updateDiscovery() {
        if panelVisible || window?.isVisible == true { model.directory.start() } else { model.directory.stop() }
    }

    /// The app lives on in the menu bar when the window is closed.
    public func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    public func windowWillClose(_ n: Notification) {
        if let w = n.object as? NSWindow, let key = windows.first(where: { $0.value === w })?.key {
            // A small window closed by its title-bar button (closeWindow() removes the action before closing).
            let action = closeActions.removeValue(forKey: key)
            windows[key] = nil
            action?()
            if window?.isVisible != true && session == nil && windows.isEmpty { NSApp.setActivationPolicy(.accessory) }
            return
        }
        guard (n.object as? NSWindow) === window else { return }
        if session == nil { NSApp.setActivationPolicy(.accessory) }   // menu bar only, no Dock icon
        DispatchQueue.main.async { [weak self] in self?.updateDiscovery() }
    }
    public func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow(); return false
    }

    @objc func showWindow() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.hosting.refreshRemoteAccessibility()
        updateDiscovery()
    }

    /// The panel's hosting switch. Turning it off while another Mac is in control asks first, as Settings does.
    private func setHosting(_ on: Bool) {
        if !on, let s = model.hosting.controlledBy {
            let a = NSAlert()
            a.messageText = "Turn off hosting?"
            a.informativeText = "\(s.peerName) is controlling this Mac. The session ends, and the virtual displays go away."
            a.addButton(withTitle: "Turn Off")
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        model.hosting.setEnabled(on)
    }

    /// Quitting the UI doesn't stop the helper: say so.
    private func quit() {
        if model.hosting.isOn {
            let a = NSAlert()
            a.messageText = "Quit Remote?"
            a.informativeText = "Hosting continues in the background: paired Macs can still control this Mac. To stop that, turn off “Allow this Mac to be controlled” first."
            a.addButton(withTitle: "Quit")
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }

    /// Remove the status item before the process goes (MenuBarAgent can relaunch an app that
    /// quit while it still owned one).
    private func removeStatusItem() {
        if let s = statusItem { NSStatusBar.system.removeStatusItem(s); statusItem = nil }
    }

    // MARK: small windows (pairing, add by address)

    private func present<V: View>(_ key: String, title: String, _ view: V, onClose: (() -> Void)? = nil) {
        windows[key]?.close()   // runs the old window's close action (cancels its pairing)
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.delegate = self
        closeActions[key] = onClose
        w.contentView = NSHostingView(rootView: view)
        w.setContentSize(w.contentView!.fittingSize)
        w.center()
        windows[key] = w
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    private func closeWindow(_ key: String) {
        closeActions[key] = nil   // the view already did what its button means
        let w = windows.removeValue(forKey: key)
        w?.close()
        if window?.isVisible != true && session == nil && windows.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }

    func showHostPairing() {
        let m = HostPairingModel(hosting: model.hosting, store: model.services.store, thisMacName: model.services.me.name,
                                 addresses: model.thisMacAddresses)
        if model.hosting.snapshot != nil { m.open() }
        present("host-pairing", title: "Pair a New Mac", HostPairingView(model: m) { [weak self] in
            self?.closeWindow("host-pairing")
        }, onClose: { m.windowClosed() })
    }

    func showClientPairing(_ k: KnownMac) {
        let m = ClientPairingModel(target: k, services: model.services, canHost: model.hosting.snapshot != nil)
        m.onPaired = { [weak self] r, a in self?.model.linkPaired(r, from: k, address: a) }
        m.onDone = { [weak self] r, allow in if allow { self?.model.setMayControl(r.peerDeviceID, true) } }
        present("client-pairing", title: "Pair with \(k.name)", ClientPairingView(model: m) { [weak self] in
            self?.closeWindow("client-pairing")
        }, onClose: { m.windowClosed() })
    }

    func showAddByAddress() {
        present("add", title: "Add a Mac", AddByAddressView(
            pair: { [weak self] name, a in
                self?.closeWindow("add")
                let n = name.trimmingCharacters(in: .whitespaces)
                self?.showClientPairing(KnownMac(id: "manual:\(a.host)", name: n.isEmpty ? a.host : n, status: .nearby,
                                                 addresses: [a], path: .manual))
            },
            close: { [weak self] in self?.closeWindow("add") }))
    }

    // MARK: sessions

    /// Connect from the menu bar panel with a one-off layout (the Mac's saved layout is left as it is).
    private func menuConnect(_ k: KnownMac, mode: Mode, screen: Int?) {
        var m = model.ensureSaved(k)
        m.mode = mode
        if let s = screen { m.screen = s }
        start(m, fromMenu: true)
    }

    @objc private func disconnect() { session?.terminate() }
    public func applicationWillTerminate(_ n: Notification) { session?.terminate(); removeStatusItem() }

    private func start() {
        guard let i = model.selectedIndex else { return }
        start(model.macs[i], fromMenu: false)
    }

    /// Paired Macs only, in the KnownMac's dial order (Bonjour, tailnet, last, manual).
    private func start(_ m: SavedMac, fromMenu: Bool) {
        guard session == nil else { return }
        let k = model.known(for: m)
        guard let id = m.pairID, let k, k.isPaired else {
            model.status = "\(m.name) must be paired first. Use Pair… to pair it."
            if fromMenu { showWindow() }
            return
        }
        guard !k.addresses.isEmpty else { model.status = "Set an address for \(m.name) first."; return }
        launch(Dial(mac: m, known: k, addresses: k.addresses, index: 0, fromMenu: fromMenu, pairID: id))
    }

    private func launch(_ d0: Dial) {
        guard let exe = Bundle.main.executablePath else { return }
        var d = d0
        let m = d.mac, a = d.address
        let path = PathDefaults.path(for: a, known: d.known)
        let bitrate = m.bitrate > 0 ? m.bitrate : PathDefaults.bitrate(path)
        var hz = m.frameRate
        if m.bitrate == 0, let cap = PathDefaults.hzCap(path) { hz = hz > 0 ? min(hz, cap) : cap }
        var args = ["--pair", d.pairID]
        args += ["--path", path.rawValue]
        args += ["--host", a.host, "--port", "\(a.port)", "--name", m.name, "--fullscreen",
                 "--bitrate", "\(bitrate)", "--codec", m.codec]
        if m.mode == .one { args += ["--displays", "1", "--screens", "\(m.screen)"] }
        if m.capture { args.append("--capture") }
        if hz > 0 { args += ["--hz", "\(hz)"] }
        if m.cursor == .remote { args.append("--remote-cursor") }
        if m.showStats { args.append("--stats") }
        if !ClipboardSetting.enabled { args.append("--no-clipboard") }   // Settings › This Mac › Share clipboard
        switch m.presenter {
        case "metal-sync": args += ["--presenter", "metal", "--present-sync", "1"]
        case "avsb": args += ["--presenter", "avsb"]
        default: args += ["--presenter", "metal", "--present-sync", "0"]
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if !FileManager.default.fileExists(atPath: Self.logPath) {
            FileManager.default.createFile(atPath: Self.logPath, contents: nil)
        }
        d.logStart = (try? FileManager.default.attributesOfItem(atPath: Self.logPath)[.size] as? Int) ?? 0
        if let fh = FileHandle(forWritingAtPath: Self.logPath) {
            fh.seekToEndOfFile()
            p.standardOutput = fh; p.standardError = fh
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.sessionEnded(proc.terminationStatus) }
        }
        do { try p.run() } catch {
            model.status = "Could not start: \(error.localizedDescription)"
            return
        }
        log("launcher: started session pid \(p.processIdentifier): \(args.joined(separator: " "))")
        d.started = Date()
        session = p
        dial = d
        // macOS 14 only lets an app come to the front if the active app hands over; the session needs to be
        // frontmost for its windows and key capture. Hand over as soon as the child is registered.
        func yield(_ tries: Int) {
            if let ra = NSRunningApplication(processIdentifier: p.processIdentifier) {
                NSApp.yieldActivation(to: ra)
            } else if tries > 0, p.isRunning {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { yield(tries - 1) }
            }
        }
        yield(60)
        model.running = true
        model.active = ActiveSession(mac: m, since: Date(), path: path, address: ManualAddress.display(a))
        model.status = ""
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)   // one Dock icon while the session runs
        watchPathInfo(from: d.logStart)
    }

    private func sessionEnded(_ code0: Int32) {
        var code = code0
        logTimer?.invalidate(); logTimer = nil
        session = nil
        guard var d = dial else { return }
        dial = nil
        model.running = false
        model.active = nil
        model.refreshScreens()
        // Unreachable at this address: try the next one (PSK authentication makes any address safe to try). The same
        // for unpaired/badKey at an address other than the last good one: a Bonjour advert anyone can send may claim
        // this Mac's id, and only the real Mac has our key.
        let refused = code == SessionExit.unpaired.rawValue || code == SessionExit.badKey.rawValue
        if refused && d.address != d.known?.record?.lastAddress { d.refusal = d.refusal ?? code }
        if code == SessionExit.unreachable.rawValue || (refused && d.address != d.known?.record?.lastAddress),
           d.index + 1 < d.addresses.count {
            d.index += 1
            model.status = "Trying \(ManualAddress.display(d.address))…"
            launch(d)
            return
        }
        if code == SessionExit.unreachable.rawValue, let r = d.refusal { code = r }   // the more telling failure
        // 0 = quit hotkey / duration; 15 = SIGTERM from Disconnect in the menu.
        let clean = code == 0 || code == SIGTERM
        if clean && Date().timeIntervalSince(d.started) > 2 { model.noteSession(d.pairID, address: d.address, allowed: true) }
        if code == SessionExit.notAllowed.rawValue { model.noteSession(d.pairID, address: nil, allowed: false) }
        model.status = clean ? "" : message(code, d)
        if d.fromMenu && clean { return }   // stay in the menu bar
        showWindow()
    }

    /// One sentence per session exit code (SessionExit), else the "disconnected: …" line the session logged.
    private func message(_ code: Int32, _ d: Dial) -> String {
        let n = d.mac.name, at = ManualAddress.display(d.address)
        switch SessionExit(rawValue: code) {
        case .unreachable?: return SessionExit.unreachable.message(name: "\(n) at \(at)")!
        case let e? where e != .ok: return e.message(name: n)!
        default: return lastDisconnectReason(since: d.logStart, mac: d.mac, at: at) ?? "Session ended (exit code \(code))."
        }
    }

    /// The "disconnected: …" line the session wrote, so a wrong address shows here instead of only in the log.
    private func lastDisconnectReason(since offset: Int, mac: SavedMac, at: String) -> String? {
        guard let s = readLog(from: offset)?.text else { return nil }
        guard let l = s.split(separator: "\n").last(where: { $0.contains("disconnected:") }),
              let r = l.range(of: "disconnected: ") else { return nil }
        let why = String(l[r.upperBound...])
        if why.contains("TLS") { return "Couldn’t set up a secure connection to \(mac.name). If it keeps failing, unpair it here and on \(mac.name), then pair again." }
        if why.contains("could not reach") { return "Couldn’t reach \(mac.name) at \(at). Is it on, and is hosting on?" }
        if why.contains("eof") { return "\(mac.name) ended the session." }
        return "Disconnected from \(mac.name): \(why)"
    }

    private func readLog(from offset: Int) -> (text: String, end: Int)? {
        guard let fh = FileHandle(forReadingAtPath: Self.logPath) else { return nil }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(max(0, offset)))
        guard let d = try? fh.readToEnd() else { return ("", offset) }
        return (String(decoding: d, as: UTF8.self), offset + d.count)
    }

    /// The session logs `session-path: {"rttMs":…,"relayed":…,"wan":…}` (SessionPathReport); the card shows the
    /// path and "Slow path".
    private func watchPathInfo(from start: Int) {
        var offset = start
        var tracker = SlowPathDetector(thresholdMs: slowPathRttMs)   // above 40 ms for 5 s off the LAN
        logTimer?.invalidate()
        logTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, var a = self.model.active, let r = self.readLog(from: offset) else { return }
            // Only whole lines; a partial last line is read again next time.
            guard let cut = r.text.lastIndex(of: "\n") else { return }
            offset += r.text[...cut].utf8.count
            guard let info = r.text[...cut].split(separator: "\n").reversed().lazy
                    .compactMap({ SessionPathReport.parse($0) }).first else { return }
            a.rttMs = info.rttMs
            if info.relayed { a.path = .tailnetRelayed }
            a.slow = tracker.add(rttMs: info.rttMs, wan: info.wan)
            if a != self.model.active { self.model.active = a }
        }
    }
}

// MARK: - Main view

/// What the window's views ask the Launcher to open.
public struct LauncherWindowActions {
    var addMac: () -> Void
    var pair: (KnownMac) -> Void
    var pairNewMac: () -> Void
    public init(addMac: @escaping () -> Void, pair: @escaping (KnownMac) -> Void, pairNewMac: @escaping () -> Void) {
        self.addMac = addMac; self.pair = pair; self.pairNewMac = pairNewMac
    }
    public static let none = LauncherWindowActions(addMac: {}, pair: { _ in }, pairNewMac: {})
}

/// The window ("Open Remote…"), which is also the settings: This Mac (hosting and permissions), Paired Macs, and each
/// saved Mac's quality and display settings.
public struct LauncherView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var hosting: HostingModel
    @ObservedObject var directory: PeerDirectory
    let connect: () -> Void
    let actions: LauncherWindowActions

    public init(model: LauncherModel, hosting: HostingModel, directory: PeerDirectory, connect: @escaping () -> Void,
                actions: LauncherWindowActions) {
        self.model = model; self.hosting = hosting; self.directory = directory; self.connect = connect; self.actions = actions
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            detail
        }
        .sheet(item: $model.editing) { m in
            EditMacSheet(model: model, mac: m)
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.sidebar {
        case .hosting?: HostingSettingsView(hosting: hosting, me: model.services.me, addresses: model.thisMacAddresses)
        case .paired?: PairedMacsView(model: model, directory: directory, actions: actions)
        case .mac?, nil:
            if let i = model.selectedIndex {
                MacDetail(model: model, mac: $model.macs[i], known: model.known(for: model.macs[i]), connect: connect,
                          pair: actions.pair)
            } else {
                ContentUnavailableView {
                    Label("No Mac selected", systemImage: "laptopcomputer")
                } description: {
                    Text("Pair a Mac listed under Pair a Mac, or add one by address.")
                } actions: {
                    Button("Add Mac by Address…", action: actions.addMac)
                }
            }
        }
    }

    private var sidebar: some View {
        List(selection: $model.sidebar) {
            Section("This Mac") {
                SidebarRow(symbol: "lock.shield", title: "Hosting",
                           subtitle: hostingSubtitle, dot: hosting.controlledBy != nil ? .orange : hosting.snapshot != nil ? .green : nil)
                    .tag(SidebarItem.hosting)
                SidebarRow(symbol: "link", title: "Paired Macs", subtitle: pairedSubtitle, dot: nil)
                    .tag(SidebarItem.paired)
            }
            Section("Macs") {
                ForEach(model.macs) { m in
                    let k = model.known(for: m)
                    SidebarRow(symbol: (k?.icon ?? .unknown).symbol, title: m.name,
                               subtitle: k?.isPaired == true ? (k?.path.map(pathLabel) ?? "Paired") : "Not paired",
                               dot: k?.online == true ? .green : nil)
                        .tag(SidebarItem.mac(m.id))
                        .contextMenu {
                            Button("Edit…") { model.editing = m }
                            Button("Duplicate") { model.duplicate(m.id) }
                            Divider()
                            Button("Delete", role: .destructive) { model.delete(m.id) }
                        }
                }
            }
            // Macs to pair with, as in the menu bar panel: unpaired ones seen nearby, and Tailscale ones online.
            let nearby = directory.macs.filter { $0.status == .nearby }
            let tailnet = directory.tailscaleRunning ? directory.macs.filter { $0.status == .tailnet && $0.online } : []
            if !nearby.isEmpty || !tailnet.isEmpty {
                Section("Pair a Mac") {
                    ForEach(nearby + tailnet) { k in
                        HStack(spacing: 6) {
                            SidebarRow(symbol: k.icon.symbol, title: k.name,
                                       subtitle: k.acceptingPairing ? "Ready to pair" : k.status == .tailnet ? "Tailscale" : "Nearby",
                                       dot: nil)
                            Spacer(minLength: 4)
                            Button("Pair…") { actions.pair(k) }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Menu {
                    Button("Pair a New Mac…", action: actions.pairNewMac)
                    Button("Add Mac by Address…", action: actions.addMac)
                } label: { Label("Add Mac", systemImage: "plus") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var hostingSubtitle: String {
        if let s = hosting.controlledBy { return "\(s.peerName) is connected" }
        switch hosting.state {
        case .off: return "Off"
        case .requiresApproval: return "Needs approval"
        case .starting: return "Starting…"
        case .on: return "On"
        case .devAgent: return "Dev LaunchAgent"
        case .failed: return "Failed"
        }
    }

    private var pairedSubtitle: String {
        let n = directory.macs.filter(\.isPaired).count
        return n == 0 ? "None yet" : n == 1 ? "1 Mac" : "\(n) Macs"
    }
}

struct SidebarRow: View {
    let symbol: String
    let title: String
    let subtitle: String
    let dot: Color?
    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                if let dot { Circle().fill(dot).frame(width: 7, height: 7).offset(x: 2, y: 1) }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }
}

func pathLabel(_ p: PathKind) -> String {
    switch p {
    case .lan: return "Local network"
    case .tailnetDirect: return "Tailnet · direct"
    case .tailnetRelayed: return "Relayed via DERP"
    case .tailnetUnknown: return "Tailnet"
    case .manual: return "By address"
    }
}

struct MacDetail: View {
    @ObservedObject var model: LauncherModel
    @Binding var mac: SavedMac
    let known: KnownMac?
    let connect: () -> Void
    let pair: (KnownMac) -> Void
    @State private var iconPicker = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    header
                    if let k = known, let r = k.record { iconRow(k, r) }
                }
                Section("Screens") {
                    Picker("Use", selection: $mac.mode) {
                        Text("One screen").tag(Mode.one)
                        Text(model.screens.count > 2 ? "All screens" : "Both screens").tag(Mode.all)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.screens.count < 2)
                    ScreenArrangement(screens: model.screens, mac: $mac)
                        .frame(height: 170)
                        .padding(.vertical, 6)
                    Text(caption).font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                Section("Stream") {
                    Picker("Quality", selection: $mac.bitrate) {
                        Text(autoLabel).tag(0)
                        Divider()
                        Text("Internet · 10 Mbps").tag(10)
                        Text("Internet · 20 Mbps").tag(20)
                        Text("Standard · 30 Mbps").tag(30)
                        Text("High · 60 Mbps").tag(60)
                        Text("Very high · 100 Mbps").tag(100)
                        Text("Maximum · 150 Mbps").tag(150)
                        Divider()
                        Text("Wired · 300 Mbps").tag(300)
                        Text("Wired · 500 Mbps").tag(500)
                    }
                    .help("Automatic picks 60 Mbps on the local network, 30 on a direct tailnet path, and 10 (at most 60 Hz) when relayed or over the internet.")
                    Picker("Frame rate", selection: $mac.frameRate) {
                        Text("Match display (\(model.maxLocalHz) Hz)").tag(0)
                        if model.maxLocalHz > 60 { Text("60 Hz").tag(60) }
                        Text("30 Hz").tag(30)
                    }
                    Picker("Codec", selection: $mac.codec) {
                        Text("HEVC").tag("hevc")
                        Text("H.264").tag("h264")
                    }
                    Picker("Cursor", selection: $mac.cursor) {
                        Text("Local · no lag").tag(CursorMode.local)
                        Text("Drawn by the remote").tag(CursorMode.remote)
                    }
                    Picker("Display", selection: $mac.presenter) {
                        Text("Fastest · Metal").tag(String?.none)
                        Text("Metal, synced to refresh").tag(String?("metal-sync"))
                        Text("System video layer").tag(String?("avsb"))
                    }
                    .help("Fastest shows each frame the moment it's decoded (about 9 ms sooner); it can tear on fast motion. Synced waits for the screen refresh.")
                }
                Section("Input and display") {
                    Toggle(isOn: $mac.capture) {
                        Text("Send all shortcuts to \(mac.name)")
                        Text("⌘Tab, Spaces, Mission Control and other system shortcuts")
                    }
                    Toggle(isOn: $mac.showStats) {
                        Text("Show stats overlay")
                        Text("Latency, frame rate and bitrate. Toggle any time with ⌃⌥⇧S.")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Divider()
            footer
        }
    }

    private var autoLabel: String {
        guard let k = known, let a = k.addresses.first else { return "Automatic · by path" }
        let p = PathDefaults.path(for: a, known: k)
        return "Automatic · \(PathDefaults.bitrate(p)) Mbps (\(pathLabel(p).lowercased()))"
    }

    private var addressLine: String {
        if let a = known?.addresses.first { return ManualAddress.display(a) }
        if mac.host.isEmpty { return "No address set" }
        return mac.port == Int(defaultPort) ? mac.host : "\(mac.host):\(mac.port)"
    }

    /// Icon: Automatic (the detected kind) or one the user picks; stored in the pair record, on this Mac only.
    private func iconRow(_ k: KnownMac, _ r: PairRecord) -> some View {
        LabeledContent("Icon") {
            Button { iconPicker.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: k.icon.symbol).frame(width: 20)
                    Text(r.iconOverride == nil ? "Automatic (\(k.kind.displayName))" : k.icon.displayName)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            .popover(isPresented: $iconPicker, arrowEdge: .bottom) {
                MacIconPicker(name: r.peerName, detected: k.kind, selection: r.iconOverride) {
                    model.setIcon(r.peerDeviceID, $0); iconPicker = false
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: (known?.icon ?? .unknown).symbol)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
            VStack(alignment: .leading, spacing: 3) {
                Text(mac.name).font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    Text(addressLine)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if let k = known { PathBadge(known: k) }
                }
                if !paired {
                    Text("Not paired. Pair it to connect.").font(.system(size: 11)).foregroundStyle(.secondary)
                } else if known?.record?.peerAllowsMe == false {
                    Text("\(mac.name) doesn't allow this Mac to control it").font(.system(size: 11)).foregroundStyle(.orange)
                }
            }
            Spacer()
            if !paired, let k = known, k.deviceID != nil || !k.addresses.isEmpty {
                Button("Pair…") { pair(k) }
                    .help("Pair with \(mac.name) to connect to it")
            }
            Button("Edit…") { model.editing = mac }
        }
        .padding(.vertical, 2)
    }

    private var caption: String {
        if mac.mode == .all { return "\(mac.name) uses every screen." }
        if model.screens.count > 1 { return "Click the screen \(mac.name) should use. The other stays on this Mac." }
        return "\(mac.name) fills this screen."
    }

    /// Linked to a pair record (not just a pairID left over from before an unpair).
    private var paired: Bool { mac.pairID != nil && known?.isPaired == true }

    private var canConnect: Bool { paired && !(known?.addresses.isEmpty ?? true) }

    private var footer: some View {
        HStack(spacing: 12) {
            if !model.status.isEmpty {
                Label(model.status, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else {
                HStack(spacing: 4) {
                    Text("End a session with").foregroundStyle(.secondary)
                    ForEach(["⌃", "⌥", "⇧", "Q"], id: \.self) { Keycap(label: $0) }
                }
                .font(.callout)
            }
            Spacer()
            Button(action: connect) {
                Text("Connect").frame(minWidth: 110)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(model.running || !canConnect)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

// MARK: - Edit sheet

struct EditMacSheet: View {
    @ObservedObject var model: LauncherModel
    @State var mac: SavedMac
    @State private var portText = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $mac.name)
                    TextField("Address", text: $mac.host, prompt: Text("IP, hostname or MagicDNS name"))
                    TextField("Port", text: $portText, prompt: Text("\(defaultPort)"))
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            HStack {
                Button("Delete", role: .destructive) { model.delete(mac.id) }
                Spacer()
                Button("Cancel") { model.editing = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    mac.port = Int(portText) ?? Int(defaultPort)
                    model.commitEdit(mac)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(mac.name.trimmingCharacters(in: .whitespaces).isEmpty
                          || (mac.pairID == nil && mac.host.trimmingCharacters(in: .whitespaces).isEmpty))
            }
            .padding(20)
        }
        .frame(width: 440)
        .onAppear {
            portText = mac.port == Int(defaultPort) ? "" : "\(mac.port)"
        }
    }
}

// MARK: - Screen arrangement

/// Local screens drawn in their real arrangement; in one-screen mode, click one to pick it.
struct ScreenArrangement: View {
    let screens: [LocalScreen]
    @Binding var mac: SavedMac
    @State private var hovered: Int?

    var body: some View {
        GeometryReader { geo in
            let layout = fit(in: geo.size)
            ZStack(alignment: .topLeading) {
                ForEach(screens) { s in
                    let r = layout[s.id] ?? .zero
                    MonitorView(screen: s, remote: isRemote(s), remoteName: mac.name,
                                hovered: hovered == s.id && mac.mode == .one && screens.count > 1)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                        .onHover { hovered = $0 ? s.id : (hovered == s.id ? nil : hovered) }
                        .onTapGesture { if mac.mode == .one { mac.screen = s.id } }
                }
            }
            .animation(.easeInOut(duration: 0.15), value: mac.mode)
            .animation(.easeInOut(duration: 0.15), value: mac.screen)
        }
    }

    private func isRemote(_ s: LocalScreen) -> Bool {
        mac.mode == .all || s.id == mac.screen || screens.count == 1
    }

    /// Scale the global screen frames into the available box (flipping to top-left), centred, with room for labels.
    private func fit(in size: CGSize) -> [Int: CGRect] {
        guard !screens.isEmpty else { return [:] }
        let u = screens.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        let gap: CGFloat = 16, labelH: CGFloat = 34
        let n = CGFloat(screens.count)
        let s = min((size.width - gap * (n - 1)) / u.width, (size.height - labelH) / u.height)
        var out: [Int: CGRect] = [:]
        let order = screens.sorted { $0.frame.minX < $1.frame.minX }
        let totalW = u.width * s + gap * (n - 1)
        let x0 = (size.width - totalW) / 2
        let y0 = (size.height - labelH - u.height * s) / 2
        for (k, scr) in order.enumerated() {
            let f = scr.frame
            out[scr.id] = CGRect(x: x0 + (f.minX - u.minX) * s + CGFloat(k) * gap,
                                 y: y0 + (u.maxY - f.maxY) * s,
                                 width: f.width * s, height: f.height * s + labelH)
        }
        return out
    }
}

struct MonitorView: View {
    let screen: LocalScreen
    let remote: Bool
    let remoteName: String
    let hovered: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(remote ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(hovered ? 0.10 : 0.05)))
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(remote ? Color.clear : Color.primary.opacity(hovered ? 0.35 : 0.18),
                                  style: StrokeStyle(lineWidth: 1, dash: remote ? [] : [4, 3]))
                VStack(spacing: 3) {
                    Text(remote ? remoteName : "This Mac")
                        .font(.system(size: 12, weight: .semibold))
                    if !remote && hovered {
                        Text("Click to use").font(.system(size: 10))
                    }
                }
                .foregroundStyle(remote ? Color.white : Color.secondary)
            }
            VStack(spacing: 1) {
                Text(screen.side.isEmpty ? screen.name : "\(screen.name) · \(screen.side)")
                    .font(.system(size: 11, weight: .medium))
                Text(screen.resolution)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.top, 6)
            .frame(height: 34, alignment: .top)
        }
        .contentShape(Rectangle())
    }
}

struct Keycap: View {
    let label: String
    var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .frame(minWidth: 18, minHeight: 18)
            .padding(.horizontal, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
    }
}

