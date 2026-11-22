import SwiftUI
import HostServiceAPI
import Shared

/// What the host menu shows. Plain values only, so the view can be rendered on its own (see HostMenu.previewPNG).
public struct HostMenuState {
    public struct Screen {
        public var width: Int; public var height: Int; public var hz: Int   // pixels
        public init(width: Int, height: Int, hz: Int) { self.width = width; self.height = height; self.hz = hz }
    }
    public var client: String?          // nil = waiting for a connection
    public var address = ""
    public var screens: [Screen] = []
    public var codec = ""
    public var mbps = 0
    public var since = Date()
    public var now = Date()
    public var port = 0
    public var keptDisplays = 0
    /// The client's round trip (pathInfo); above 40 ms the card says "Slow path".
    public var rttMs: Double?
    /// The client's icon (its kind, or the user's choice for it); nil draws the generic screens.
    public var clientKind: MacKind?
    public init(client: String? = nil, address: String = "", screens: [Screen] = [], codec: String = "", mbps: Int = 0,
                since: Date = Date(), now: Date = Date(), port: Int = 0, keptDisplays: Int = 0, rttMs: Double? = nil,
                clientKind: MacKind? = nil) {
        self.client = client; self.address = address; self.screens = screens; self.codec = codec; self.mbps = mbps
        self.since = since; self.now = now; self.port = port; self.keptDisplays = keptDisplays; self.rttMs = rttMs
        self.clientKind = clientKind
    }

    /// From the helper's status snapshot (the UI side of hosting). `clientKind` overrides the snapshot's peerKind
    /// (the user's icon choice for that Mac).
    public init(snapshot s: HostStatusSnapshot, now: Date = Date(), clientKind: MacKind? = nil) {
        self.init(port: Int(s.port), keptDisplays: s.virtualDisplays)
        self.now = now
        if let x = s.session {
            client = x.peerName
            self.clientKind = clientKind ?? x.peerKind
            address = x.address == x.peerName ? "" : x.address
            screens = x.displays.map { d in
                let k = max(1, min(2, d.scale))
                return Screen(width: d.width * k, height: d.height * k, hz: d.refresh > 0 ? d.refresh : 60)
            }
            codec = x.codec; mbps = x.bitrateMbps; since = x.since; rttMs = x.rttMs
        }
    }
}

public final class HostMenuModel: ObservableObject {
    @Published public var state = HostMenuState()
    public init() {}
}

/// The top of the host's menu bar menu: who is connected and what is being streamed, or that rhost is waiting.
/// The actions (Bring windows here, Disconnect) are ordinary menu items below it.
public struct HostMenuHeader: View {
    @ObservedObject var model: HostMenuModel
    public init(model: HostMenuModel) { self.model = model }
    public var body: some View { HostMenuCard(s: model.state) }
}

public struct HostMenuCard: View {
    let s: HostMenuState
    public init(s: HostMenuState) { self.s = s }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            details
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .frame(width: 300, alignment: .leading)
    }

    private var connected: Bool { s.client != nil }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(connected ? Color.accentColor : Color.secondary.opacity(0.25))
                Image(systemName: connected ? (s.clientKind?.symbol ?? "display.2") : "display")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(connected ? Color.white : Color.primary)
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(s.client ?? "Remote")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(connected ? Color.green : Color.secondary.opacity(0.6)).frame(width: 6, height: 6)
                    Text(connected ? (s.address.isEmpty ? "Connected" : "Connected from \(s.address)")
                                   : "Waiting for a connection")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 7) {
            if connected {
                HStack(spacing: 10) {
                    ScreenGlyphs(screens: s.screens).frame(width: 46, height: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.screens.count == 1 ? "One screen" : s.screens.count == 2 ? "Both screens" : "\(s.screens.count) screens")
                            .font(.system(size: 12, weight: .medium))
                        Text(resolutionLine).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.bottom, 2)
                Divider()
                row("film", "Video", "\(s.codec.uppercased()) · \(s.mbps) Mbps per screen")
                row("clock", "Connected for", elapsed)
                if let r = s.rttMs {
                    if r > slowPathRttMs {
                        HStack(spacing: 8) {
                            Image(systemName: "tortoise.fill").font(.system(size: 11)).foregroundStyle(.orange).frame(width: 16)
                            Text("Slow path (RTT \(Int(r.rounded())) ms)").font(.system(size: 12)).foregroundStyle(.orange)
                            Spacer(minLength: 0)
                        }
                    } else {
                        row("bolt.horizontal", "Round trip", "\(Int(r.rounded())) ms")
                    }
                }
            } else {
                row("network", "Listening on", "port \(s.port)")
                row("rectangle.on.rectangle", "Virtual screens",
                    s.keptDisplays == 0 ? "none" : "\(s.keptDisplays) ready")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
    }

    private var resolutionLine: String {
        let sizes = Set(s.screens.map { "\($0.width)×\($0.height) at \($0.hz) Hz" })
        if sizes.count == 1, let one = sizes.first { return s.screens.count > 1 ? "Each \(one)" : one }
        return s.screens.map { "\($0.width)×\($0.height)" }.joined(separator: " + ")
    }

    private var elapsed: String {
        let t = max(0, Int(s.now.timeIntervalSince(s.since)))
        let h = t / 3600, m = t / 60 % 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    private func row(_ symbol: String, _ key: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(key).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).font(.system(size: 12).monospacedDigit()).lineLimit(1)
        }
    }
}

/// Above this round trip a session is on a slow path (docs/USAGE.md, "Pairing and connecting").
public let slowPathRttMs: Double = 40

/// Small drawing of the streamed screens side by side, all lit.
struct ScreenGlyphs: View {
    let screens: [HostMenuState.Screen]

    var body: some View {
        Canvas { ctx, size in
            guard !screens.isEmpty else { return }
            let gap: CGFloat = 3, n = CGFloat(screens.count)
            let tw = screens.reduce(0) { $0 + CGFloat($1.width) }
            let th = screens.map { CGFloat($0.height) }.max() ?? 1
            let sc = min((size.width - gap * (n - 1)) / tw, size.height / th)
            var x = (size.width - (tw * sc + gap * (n - 1))) / 2
            for scr in screens {
                let w = CGFloat(scr.width) * sc, h = CGFloat(scr.height) * sc
                let r = CGRect(x: x, y: (size.height - h) / 2, width: w, height: h).insetBy(dx: 0.5, dy: 0.5)
                ctx.fill(Path(roundedRect: r, cornerRadius: 2.5, style: .continuous), with: .color(.accentColor))
                x += w + gap
            }
        }
    }
}
