import AppKit
import SwiftUI

// The README's "How it works" diagram: the host's pipeline runs down the left, the client's runs up the right, and
// the link joins them at the bottom. Rendered like the screenshots, in both schemes.

private enum D {
    static let stepW: CGFloat = 300
    static let stepH: CGFloat = 58
    static let gap: CGFloat = 26          // between steps, holds the arrow
    static let headerH: CGFloat = 62
    static let linkW: CGFloat = 250
    static let pad: CGFloat = 18
}

private struct Step: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.accentColor.opacity(0.14)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(width: D.stepW, height: D.stepH)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
    }
}

private struct VArrow: View {
    let up: Bool
    var body: some View {
        Image(systemName: up ? "arrow.up" : "arrow.down")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.tertiary)
            .frame(height: D.gap)
    }
}

private struct Column: View {
    let symbol: String
    let title: String
    let subtitle: String
    let steps: [(String, String, String)]
    let up: Bool
    let footer: String
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 24, weight: .regular))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 17, weight: .bold))
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(width: D.stepW, height: D.headerH, alignment: .topLeading)
            ForEach(steps.indices, id: \.self) { i in
                if i > 0 { VArrow(up: up) }
                Step(symbol: steps[i].0, title: steps[i].1, detail: steps[i].2)
            }
            Text(footer).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: D.stepW, alignment: .leading)
                .padding(.top, 14)
        }
        .padding(D.pad)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
    }
}

private struct HArrow: View {
    let right: Bool
    let label: String
    let strong: Bool
    var body: some View {
        VStack(spacing: 4) {
            Text(label).font(.system(size: 12, weight: strong ? .semibold : .regular))
                .foregroundStyle(strong ? Color.primary : Color.secondary)
            HStack(spacing: 0) {
                if !right { Image(systemName: "arrowtriangle.left.fill").font(.system(size: 10)) }
                Rectangle().frame(height: strong ? 2.5 : 1.5)
                if right { Image(systemName: "arrowtriangle.right.fill").font(.system(size: 10)) }
            }
            .foregroundStyle(strong ? Color.accentColor : Color.secondary)
        }
        .frame(width: D.linkW - 24)
    }
}

struct HowItWorksDiagram: View {
    let scheme: Scheme
    var body: some View {
        // The link sits level with the last step of each column.
        let lastStepMid = D.pad + D.headerH + 4 * (D.stepH + D.gap) + D.stepH / 2
        HStack(alignment: .top, spacing: 0) {
            Column(symbol: "laptopcomputer", title: "Host Mac", subtitle: "The Mac you control. Runs Remote Host.",
                   steps: [("plus.rectangle.on.rectangle", "Virtual displays", "CGVirtualDisplay, one per screen"),
                           ("record.circle", "Capture", "ScreenCaptureKit, with dirty rects"),
                           ("square.grid.2x2", "Tiles", "2x2 grid, changed tiles only"),
                           ("film", "Encode", "VideoToolbox HEVC"),
                           ("arrow.up.right", "Send", "Relay socket, TCP 7878")],
                   up: false, footer: "Also injects input and detects the lock screen.")
            VStack(spacing: 14) {
                HArrow(right: true, label: "HEVC tiles", strong: true)
                HArrow(right: false, label: "Mouse, keys, acks, pings", strong: false)
                Text("TLS 1.2, ECDHE-PSK\nThe client opens the connection.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(width: D.linkW)
            .padding(.top, lastStepMid - 30)
            Column(symbol: "display", title: "Client Mac", subtitle: "The Mac you sit at. Runs Remote.",
                   steps: [("macwindow", "Show", "A full-screen window per display"),
                           ("bolt", "Present", "Metal, no wait for vsync"),
                           ("film", "Decode", "VideoToolbox HEVC"),
                           ("square.grid.2x2", "Assemble", "Tiles back into frames"),
                           ("arrow.down.left", "Receive", "One TCP connection")],
                   up: true, footer: "Also draws the lock-screen and stats overlays.")
        }
        .padding(28)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(scheme.windowBackground))
        .padding(2)
    }
}

@MainActor func writeDiagram(_ scheme: Scheme) {
    write(HowItWorksDiagram(scheme: scheme), "how-it-works", scheme: scheme)
}
