import AppKit
import SwiftUI
import Shared

/// Per-display numbers for the stats overlay (one window of ~1s).
public struct StreamStats: Equatable {
    public var fps = 0
    public var mbps = 0.0
    public var latency: Double?      // capture -> on screen, median ms
    public var latencyP95: Double?
    public var encode: Double?
    public var network: Double?
    public var decode: Double?
    public var rtt: Double?
    public var width = 0, height = 0
    public var codec = ""
    /// How the stream travels, from the session's pathInfo; nil hides the row (LAN sessions before pathInfo exists).
    public var path: StreamPath?
    public init(fps: Int = 0, mbps: Double = 0.0, latency: Double? = nil, latencyP95: Double? = nil, encode: Double? = nil,
                network: Double? = nil, decode: Double? = nil, rtt: Double? = nil, width: Int = 0, height: Int = 0,
                codec: String = "", path: StreamPath? = nil) {
        self.fps = fps; self.mbps = mbps; self.latency = latency; self.latencyP95 = latencyP95; self.encode = encode
        self.network = network; self.decode = decode; self.rtt = rtt; self.width = width; self.height = height
        self.codec = codec; self.path = path
    }
}

/// The path hint shown in the stats overlay and the menu bar card.
public enum StreamPath: String, Equatable, Sendable {
    case lan, wan, relayed
    /// From the session's PathInfo: relayed wins, then wan.
    public init(_ p: PathInfo) { self = p.relayed ? .relayed : p.wan ? .wan : .lan }
    public var label: String {
        switch self {
        case .lan: return "Local network"
        case .wan: return "Internet · direct"
        case .relayed: return "Relayed via DERP"
        }
    }
}

public enum LockPhase: Equatable { case typing, checking, failed }

/// State shared between the client and the SwiftUI overlay drawn on top of one stream view.
public final class OverlayModel: ObservableObject {
    @Published public var locked = false
    @Published public var typed = 0
    @Published public var phase = LockPhase.typing
    @Published public var macName = "Mac"
    @Published public var showStats = false
    @Published public var stats = StreamStats()
    @Published public var displayLabel = ""
    public init() {}
}

/// Hosting view that never takes mouse events, so clicks and moves reach the stream view underneath.
public final class PassthroughHostingView<V: View>: NSHostingView<V> {
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

public struct StreamOverlay: View {
    @ObservedObject var model: OverlayModel
    public init(model: OverlayModel) { self.model = model }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            if model.locked {
                LockScreen(model: model)
                    .transition(.opacity)
            }
            if model.showStats {
                StatsHUD(stats: model.stats, label: model.displayLabel)
                    .padding(14)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.easeInOut(duration: 0.25), value: model.locked)
        .animation(.easeInOut(duration: 0.15), value: model.showStats)
    }
}

// MARK: - Lock screen

public struct LockScreen: View {
    @ObservedObject var model: OverlayModel
    public init(model: OverlayModel) { self.model = model }
    @State private var shake: CGFloat = 0
    @State private var caretOn = true
    private let caretTimer = Timer.publish(every: 0.55, on: .main, in: .common).autoconnect()

    public var body: some View {
        ZStack {
            Rectangle().fill(Color.black.opacity(0.55))
            VStack(spacing: 0) {
                ZStack {
                    Circle().fill(Color.white.opacity(0.10)).frame(width: 64, height: 64)
                    Image(systemName: "lock.fill")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
                Text(model.macName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.top, 16)
                Text("Locked")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.top, 3)
                passwordField
                    .padding(.top, 22)
                    .modifier(Shake(amount: shake))
                hint
                    .frame(height: 18)
                    .padding(.top, 12)
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 32)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
            )
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
        }
        .onReceive(caretTimer) { _ in caretOn.toggle() }
        .onChange(of: model.phase) { _, p in
            if p == .failed { withAnimation(.linear(duration: 0.4)) { shake += 1 } }
        }
    }

    private var passwordField: some View {
        HStack(spacing: 6) {
            if model.phase == .checking {
                ProgressView().controlSize(.small).tint(.white)
                Text("Unlocking…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
            } else if model.typed == 0 {
                Text("Enter password").font(.system(size: 13)).foregroundStyle(.white.opacity(0.4))
                Spacer(minLength: 0)
            } else {
                ForEach(0..<min(model.typed, 24), id: \.self) { _ in
                    Circle().fill(.white).frame(width: 7, height: 7)
                }
                Rectangle().fill(.white).frame(width: 1.5, height: 16).opacity(caretOn ? 1 : 0)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .frame(width: 260, height: 36)
        .background(Capsule().fill(Color.white.opacity(0.12)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(model.phase == .failed ? 0 : 0.15)))
        .overlay(Capsule().strokeBorder(Color.red.opacity(model.phase == .failed ? 0.6 : 0)))
    }

    @ViewBuilder private var hint: some View {
        switch model.phase {
        case .failed:
            Text("That didn’t unlock it. Try again.").foregroundStyle(Color(red: 1, green: 0.55, blue: 0.5))
        case .checking:
            Text(" ")
        case .typing:
            HStack(spacing: 4) {
                Text("Type your password, then press").foregroundStyle(.white.opacity(0.5))
                Text("return")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.12)))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }
}

struct Shake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 8 * sin(amount * .pi * 6), y: 0))
    }
}

// MARK: - Stats HUD

public struct StatsHUD: View {
    let stats: StreamStats
    let label: String
    public init(stats: StreamStats, label: String) { self.stats = stats; self.label = label }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(latencyColor).frame(width: 7, height: 7)
                Text(label).font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 12)
                Text("⌃⌥⇧S").font(.system(size: 10)).foregroundStyle(.white.opacity(0.4))
            }
            .padding(.bottom, 2)
            row("Latency", ms(stats.latency) + (stats.latencyP95.map { String(format: "  p95 %.0f", $0) } ?? ""))
            row("Frame rate", "\(stats.fps) fps")
            row("Bitrate", String(format: "%.1f Mbps", stats.mbps))
            Divider().overlay(Color.white.opacity(0.15)).padding(.vertical, 2)
            row("Encode", ms(stats.encode))
            row("Network", ms(stats.network))
            row("Decode", ms(stats.decode))
            row("Ping", ms(stats.rtt))
            if let p = stats.path {
                HStack {
                    Text("Path").foregroundStyle(.white.opacity(0.55))
                    Spacer()
                    if p == .relayed { Image(systemName: "tortoise.fill").font(.system(size: 9)).foregroundStyle(.orange) }
                    Text(p.label).foregroundStyle(p == .relayed ? Color.orange : Color.white)
                }
            }
            if stats.width > 0 {
                row("Stream", "\(stats.width)×\(stats.height) \(stats.codec.uppercased())")
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white)
        .padding(12)
        .frame(width: 230)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(white: 0.08).opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.1)))
    }

    private var latencyColor: Color {
        guard let l = stats.latency else { return .gray }
        return l < 30 ? .green : l < 60 ? .yellow : .red
    }

    private func ms(_ v: Double?) -> String { v.map { String(format: "%.1f ms", $0) } ?? "–" }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.white.opacity(0.55))
            Spacer()
            Text(v)
        }
    }
}
