// Renders the README screenshots offline from the real SwiftUI views, with made-up data only (RemoteUI's fakes:
// RemoteServices.fake(), FakeData). Nothing here reads the screen, browses Bonjour, runs the Tailscale CLI or reads the
// computer name: every image is drawn by an offscreen NSHostingView (cacheDisplay), which unlike ImageRenderer also
// draws AppKit-backed controls such as buttons.
// Run: scripts/render-screenshots/render.sh   (writes docs/images/*.png)
import AppKit
import SwiftUI
import Discovery
import HostServiceAPI
import Pairing
import RemoteUI
import Shared

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "docs/images"

// The launcher model reads "macs" from the volatile argument domain, so no saved Macs are read or written.
// LauncherModel still saves "selectedMac" under this binary's own defaults domain; that domain is removed at the end.
func fakeMacs() -> [SavedMac] {
    var a = SavedMac(); a.name = "Studio Mac"; a.pairID = FakeData.studio.peerDeviceID; a.bitrate = 60
    var b = SavedMac(); b.name = "Mac mini"; b.pairID = FakeData.mini.peerDeviceID
    return [a, b]
}
UserDefaults.standard.setVolatileDomain(["macs": try! JSONEncoder().encode(fakeMacs())], forName: UserDefaults.argumentDomain)

let fakeScreens = [
    LocalScreen(id: 0, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), name: "Studio Display", side: "Left",
                resolution: "3840×2160 · 120 Hz"),
    LocalScreen(id: 1, frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080), name: "Studio Display", side: "Right",
                resolution: "3840×2160 · 120 Hz"),
]

enum Scheme: String, CaseIterable { case dark, light }

extension Scheme {
    var cs: ColorScheme { self == .dark ? .dark : .light }
    var appearance: NSAppearance { NSAppearance(named: self == .dark ? .darkAqua : .aqua)! }
    /// Stand-in for the menu / panel material (which can't be rendered offscreen).
    var menuBackground: Color { self == .dark ? Color(white: 0.17) : Color(white: 0.96) }
    /// Stand-in for a window background.
    var windowBackground: Color { self == .dark ? Color(white: 0.16) : Color(white: 0.93) }
}

/// Draws its controls as in the active window (accent-coloured switches and default buttons), not greyed out.
final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

/// Draws `view` through an offscreen window so AppKit-backed controls (buttons) draw too. No screen capture.
/// `scale` is pixels per point (2 = @2x).
@MainActor func snapshot<V: View>(_ view: V, scheme: Scheme, size fixed: NSSize? = nil, scale: CGFloat = 2) -> NSBitmapImageRep {
    var out: NSBitmapImageRep!
    scheme.appearance.performAsCurrentDrawingAppearance {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme.cs).environment(\.controlActiveState, .key).environment(\.remoteStillRender, true))
        host.appearance = scheme.appearance
        let size = fixed ?? host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        let win = KeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        win.appearance = scheme.appearance
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        // Let SwiftUI settle (Form and List lay out over a couple of passes).
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded()),
                                   pixelsHigh: Int((size.height * scale).rounded()),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size   // `scale` times the pixels of the point size
        host.cacheDisplay(in: host.bounds, to: rep)
        out = rep
    }
    return out
}

@MainActor func write<V: View>(_ view: V, _ name: String, scheme: Scheme, size fixed: NSSize? = nil) {
    let rep = snapshot(view, scheme: scheme, size: fixed)
    let png = rep.representation(using: .png, properties: [:])!
    let url = URL(fileURLWithPath: "\(outDir)/\(name)-\(scheme.rawValue).png")
    try! png.write(to: url)
    print("wrote \(url.path) (\(Int(rep.size.width))x\(Int(rep.size.height)) pt)")
}

func card<V: View>(_ v: V, _ scheme: Scheme, radius: CGFloat = 10) -> some View {
    v.background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(scheme.menuBackground))
        .padding(16)
}

func windowCard<V: View>(_ v: V, _ scheme: Scheme) -> some View {
    v.background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(scheme.windowBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        .padding(16)
}

/// A launcher model on fakes only, with the discovered Macs fed in synchronously.
func fakeModel(_ hosting: HostingState) -> LauncherModel {
    let m = LauncherModel(services: .fake(hosting: hosting))
    m.screens = fakeScreens
    m.directory.ingest(bonjour: FakeData.bonjour, tailscale: FakeData.tailnet)
    return m
}

let now = Date()
let waiting = HostingState.on(FakeData.snapshot())
let controlled = HostingState.on(FakeData.snapshot(session: FakeData.hostSession(since: now.addingTimeInterval(-754))))

MainActor.assumeIsolated {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)

    for scheme in Scheme.allCases {
        // The host card (now in the panel's This Mac section): a client connected on two 4K 120 Hz screens, and idle.
        let connected = HostMenuState(client: "MacBook Air", address: "192.168.1.21",
                                      screens: [.init(width: 3840, height: 2160, hz: 120), .init(width: 3840, height: 2160, hz: 120)],
                                      codec: "hevc", mbps: 150, since: now.addingTimeInterval(-754), now: now, port: 7878, rttMs: 3.1,
                                      clientKind: .laptop)
        write(card(HostMenuCard(s: connected).padding(.vertical, 8), scheme), "host-menu-connected", scheme: scheme)
        write(card(HostMenuCard(s: HostMenuState(port: 7878, keptDisplays: 2)).padding(.vertical, 8), scheme),
              "host-menu-idle", scheme: scheme)

        // The menu bar panel: hosting on and idle, with paired, Nearby and Tailscale Macs.
        let idle = fakeModel(waiting)
        write(card(MenuBarPanel(model: idle, actions: .none, now: now), scheme, radius: 12), "client-panel", scheme: scheme)
        // Controlling the Studio Mac over the LAN.
        let live = fakeModel(waiting)
        live.active = ActiveSession(mac: live.macs[0], since: now.addingTimeInterval(-754), path: .lan, address: "Studio-Mac.local")
        write(card(MenuBarPanel(model: live, actions: .none, now: now), scheme, radius: 12), "client-panel-connected", scheme: scheme)
        // This Mac being controlled: the host card with Bring Windows Here and Disconnect.
        let hosted = fakeModel(controlled)
        write(card(MenuBarPanel(model: hosted, actions: .none, now: now), scheme, radius: 12), "panel-hosting", scheme: scheme)
        // Hosting off, and a relayed session on a slow path.
        let wan = fakeModel(.off)
        wan.active = ActiveSession(mac: wan.macs[1], since: now.addingTimeInterval(-95), path: .tailnetRelayed,
                                   address: "mac-mini.example-tail.ts.net", rttMs: 142, slow: true)
        write(card(MenuBarPanel(model: wan, actions: .none, now: now), scheme, radius: 12), "panel-relayed", scheme: scheme)

        // Settings: This Mac (hosting, its addresses and permissions), and Paired Macs.
        let addrs0 = [("MacBook-Pro.local", "Local network"), ("192.168.1.24", "Local network"),
                      ("macbook-pro.example-tail.ts.net", "Tailscale"), ("100.101.7.12", "Tailscale")]
        let s1 = fakeModel(.on(FakeData.snapshot(screenRecording: true, accessibility: false)))
        write(windowCard(HostingSettingsView(hosting: s1.hosting, me: FakeData.me, addresses: ThisMacAddresses(fixed: addrs0)).frame(width: 620, height: 720), scheme),
              "settings-hosting", scheme: scheme)
        write(windowCard(PairedMacsView(model: s1, directory: s1.directory, actions: .none).frame(width: 720, height: 390), scheme),
              "settings-paired", scheme: scheme)
        // The icon picker (from Settings › Paired Macs or the Mac's settings): Mac mini, shown as automatic.
        write(windowCard(MacIconPicker(name: "Mac mini", detected: .mini, selection: nil) { _ in }, scheme),
              "icon-picker", scheme: scheme)

        // Pairing, on the Mac that shows the code.
        let code = PairingWindowInfo(code: "482913", expires: now.addingTimeInterval(272), state: .waiting)
        let addrs = [("MacBook-Pro.local", "Local network"), ("192.168.1.24", "Local network"),
                     ("macbook-pro.example-tail.ts.net", "Tailscale"), ("100.101.7.12", "Tailscale")]
        write(windowCard(HostPairingView(model: HostPairingModel(info: code, thisMacName: "MacBook Pro", addresses: addrs),
                                         now: now) {}, scheme),
              "pair-host-code", scheme: scheme)
        var entering = code; entering.state = .inProgress; entering.peerAddress = "192.168.1.21"
        write(windowCard(HostPairingView(model: HostPairingModel(info: entering, thisMacName: "MacBook Pro"), now: now) {}, scheme),
              "pair-host-entering", scheme: scheme)
        var wrong = code; wrong.state = .wrongCode; wrong.peerAddress = "192.168.1.21"
        write(windowCard(HostPairingView(model: HostPairingModel(info: wrong, thisMacName: "MacBook Pro"), now: now) {}, scheme),
              "pair-host-wrong", scheme: scheme)
        var done = code; done.state = .paired; done.peerName = "MacBook Air"; done.peerAddress = "192.168.1.21"
        done.peerKind = .laptop
        write(windowCard(HostPairingView(model: HostPairingModel(info: done, thisMacName: "MacBook Pro"), now: now) {}, scheme),
              "pair-host-paired", scheme: scheme)

        // Pairing, on the Mac that types the code.
        write(windowCard(ClientPairingView(model: ClientPairingModel(name: "Ana's MacBook Air", code: "4829", kind: .laptop)) {}, scheme),
              "pair-client-entry", scheme: scheme)
        write(windowCard(ClientPairingView(model: ClientPairingModel(name: "Ana's MacBook Air", code: "482913", phase: .pairing, kind: .laptop)) {}, scheme),
              "pair-client-progress", scheme: scheme)
        let rec = PairRecord(peerDeviceID: "x", peerName: "Ana's MacBook Air", peerMayControlMe: false, peerKind: .laptop)
        write(windowCard(ClientPairingView(model: ClientPairingModel(name: "Ana's MacBook Air", code: "482913", phase: .success(rec))) {}, scheme),
              "pair-client-success", scheme: scheme)
        write(windowCard(ClientPairingView(model: ClientPairingModel(name: "Ana's MacBook Air", code: "482914",
                                                                      phase: .failure(.wrongCode), kind: .laptop)) {}, scheme),
              "pair-client-error", scheme: scheme)
    }

    // The overlays are drawn over the video, so they look the same in both modes.
    let backdrop = LinearGradient(colors: [Color(red: 0.16, green: 0.22, blue: 0.42), Color(red: 0.45, green: 0.25, blue: 0.48)],
                                  startPoint: .topLeading, endPoint: .bottomTrailing)
    var s = StreamStats()
    s.fps = 60; s.mbps = 41.7; s.latency = 15.2; s.latencyP95 = 24.0
    s.encode = 7.9; s.network = 2.1; s.decode = 3.4; s.rtt = 4.6
    s.width = 3840; s.height = 2160; s.codec = "hevc"
    write(StatsHUD(stats: s, label: "Studio Mac").padding(14).background(backdrop), "stats-hud", scheme: .dark)
    var r = s
    r.mbps = 9.6; r.latency = 168.0; r.latencyP95 = 190.0; r.network = 141.0; r.rtt = 142.0; r.path = .relayed
    write(StatsHUD(stats: r, label: "Mac mini").padding(14).background(backdrop), "stats-hud-relayed", scheme: .dark)

    let om = OverlayModel()
    om.locked = true; om.macName = "Studio Mac"; om.typed = 8
    write(LockScreen(model: om).frame(width: 760, height: 460).background(backdrop), "lock-screen", scheme: .dark)

    // The README hero (Hero.swift): panel, pairing code and HUD on a stylised desktop.
    // Its HUD shows a wired LAN session: about 10 ms from capture to decoded frame.
    var wired = s
    wired.latency = 9.8; wired.latencyP95 = 13.6
    wired.encode = 6.4; wired.network = 0.8; wired.decode = 1.2; wired.rtt = 0.6
    for scheme in Scheme.allCases { writeHero(scheme, hosting: waiting, screens: fakeScreens, stats: wired, now: now) }

    // The README's "How it works" diagram (Diagram.swift).
    for scheme in Scheme.allCases { writeDiagram(scheme) }

    UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
}
