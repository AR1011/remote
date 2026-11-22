// The README hero (docs/images/hero-{dark,light}.png): a stylised desktop with a menu bar strip, the menu bar panel
// dropping from Remote's status item, the host's pairing-code card and the stats HUD, plus a short title. Every piece
// is the real view, pre-rendered by snapshot() and placed here as a bitmap, so AppKit-backed controls and shadows
// survive the composition. Made-up data only.
import AppKit
import SwiftUI
import Discovery
import HostServiceAPI
import Pairing
import RemoteUI

enum HeroLayout {
    static let canvas = CGSize(width: 1200, height: 675)
    static let menuBarHeight: CGFloat = 26
    static let margin: CGFloat = 72
    /// Centre of Remote's status item in the menu bar; the panel hangs centred below it.
    static let statusItemX: CGFloat = 952
    /// The system items right of Remote's, by centre x.
    static let systemItems: [(symbol: String, x: CGFloat)] =
        [("wifi", 994), ("battery.75percent", 1030), ("magnifyingglass", 1067), ("switch.2", 1100)]
    static let clockRight: CGFloat = 1184
    static let pairingOrigin = CGPoint(x: margin, y: 262)
}

extension Scheme {
    var wallpaper: LinearGradient {
        // Vertical only: every row is one colour, which keeps the PNG small.
        let stops: [Color] = self == .dark
            ? [Color(red: 0.07, green: 0.09, blue: 0.19), Color(red: 0.15, green: 0.14, blue: 0.32),
               Color(red: 0.31, green: 0.17, blue: 0.37)]
            : [Color(red: 0.78, green: 0.86, blue: 0.98), Color(red: 0.88, green: 0.87, blue: 0.97),
               Color(red: 0.98, green: 0.88, blue: 0.89)]
        return LinearGradient(colors: stops, startPoint: .top, endPoint: .bottom)
    }
    var heroInk: Color { self == .dark ? .white : Color(red: 0.09, green: 0.10, blue: 0.18) }
    var heroInkSecondary: Color {
        self == .dark ? Color.white.opacity(0.72) : Color(red: 0.20, green: 0.22, blue: 0.32).opacity(0.85)
    }
    var menuBarFill: Color { self == .dark ? Color.black.opacity(0.28) : Color.white.opacity(0.45) }
    var shadowStrength: Double { self == .dark ? 0.55 : 0.22 }
}

/// A pre-rendered view, drawn at `scale` times its point size.
struct Piece {
    let image: NSImage
    let size: CGSize
    @MainActor init<V: View>(_ v: V, _ scheme: Scheme, scale: CGFloat = 1) {
        let rep = snapshot(v, scheme: scheme, scale: 2 * scale)
        let img = NSImage(size: rep.size); img.addRepresentation(rep)
        image = img
        size = CGSize(width: rep.size.width * scale, height: rep.size.height * scale)
    }
}

struct HeroView: View {
    let scheme: Scheme
    let panel: Piece, pairing: Piece, hud: Piece

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(scheme.wallpaper)
            menuBar
            title.offset(x: HeroLayout.margin, y: 100)
            placed(pairing, x: HeroLayout.pairingOrigin.x, y: HeroLayout.pairingOrigin.y)
            // Overlaps only the card's empty right margin, so no text or button of the card is covered.
            placed(hud, x: HeroLayout.pairingOrigin.x + pairing.size.width - 16, y: HeroLayout.pairingOrigin.y + 96)
            placed(panel, x: HeroLayout.statusItemX - panel.size.width / 2, y: HeroLayout.menuBarHeight + 6)
        }
        .frame(width: HeroLayout.canvas.width, height: HeroLayout.canvas.height, alignment: .topLeading)
        .clipped()
    }

    var title: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "display.2").font(.system(size: 30, weight: .semibold))
                Text("Remote").font(.system(size: 40, weight: .bold))
            }
            .foregroundStyle(scheme.heroInk)
            Text("Your other Mac, on your screen.")
                .font(.system(size: 22, weight: .semibold)).foregroundStyle(scheme.heroInk)
            Text("Low latency, paired with a code, LAN or Tailscale.")
                .font(.system(size: 17)).foregroundStyle(scheme.heroInkSecondary)
        }
    }

    var menuBar: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(scheme.menuBarFill)
                .frame(width: HeroLayout.canvas.width, height: HeroLayout.menuBarHeight)
            // Remote's status item, highlighted because its panel is open.
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(scheme.heroInk.opacity(scheme == .dark ? 0.22 : 0.12))
                .frame(width: 34, height: 20)
                .overlay(Image(systemName: "display.2").font(.system(size: 13, weight: .medium)))
                .position(x: HeroLayout.statusItemX, y: HeroLayout.menuBarHeight / 2)
            ForEach(HeroLayout.systemItems, id: \.symbol) { item in
                Image(systemName: item.symbol).position(x: item.x, y: HeroLayout.menuBarHeight / 2)
            }
            Text("Sun 9:41").monospacedDigit()
                .frame(width: 80, height: HeroLayout.menuBarHeight, alignment: .trailing)
                .position(x: HeroLayout.clockRight - 40, y: HeroLayout.menuBarHeight / 2)
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(scheme.heroInk.opacity(0.9))
    }

    func placed(_ p: Piece, x: CGFloat, y: CGFloat) -> some View {
        Image(nsImage: p.image)
            .resizable()
            .interpolation(.high)
            .frame(width: p.size.width, height: p.size.height)
            .shadow(color: .black.opacity(scheme.shadowStrength * 0.5), radius: 3, y: 1)
            .shadow(color: .black.opacity(scheme.shadowStrength), radius: 28, y: 16)
            .offset(x: x, y: y)
    }
}

/// The panel with hosting on and waiting, two paired Macs, one Nearby and one Tailscale Mac: short enough to show
/// whole at full size.
@MainActor func heroPanel(_ hosting: HostingState, screens: [LocalScreen]) -> LauncherModel {
    let m = LauncherModel(services: .fake(hosting: hosting, records: [FakeData.studio, FakeData.mini]))
    m.screens = screens
    m.directory.ingest(bonjour: FakeData.bonjour.filter { $0.serviceName != "Office iMac" },
                       tailscale: FakeData.tailnet.filter { $0.hostName != "home-imac" })
    return m
}

@MainActor func writeHero(_ scheme: Scheme, hosting: HostingState, screens: [LocalScreen], stats: StreamStats, now: Date) {
    let model = heroPanel(hosting, screens: screens)
    let panel = Piece(MenuBarPanel(model: model, actions: .none, now: now)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(scheme.menuBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12))), scheme)
    let info = PairingWindowInfo(code: "482913", expires: now.addingTimeInterval(272), state: .waiting)
    let pairing = Piece(HostPairingView(model: HostPairingModel(info: info, thisMacName: "MacBook Pro"), now: now) {}
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(scheme.windowBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12))), scheme)
    // The HUD is drawn over video, so it is dark in both schemes.
    let hud = Piece(StatsHUD(stats: stats, label: "Studio Mac"), .dark)
    write(HeroView(scheme: scheme, panel: panel, pairing: pairing, hud: hud), "hero", scheme: scheme, size: HeroLayout.canvas)
}
