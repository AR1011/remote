import SwiftUI

private struct StillRenderKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Set by the screenshot harness: draw controls that AppKit would grey out in an inactive offscreen window.
    public var remoteStillRender: Bool {
        get { self[StillRenderKey.self] }
        set { self[StillRenderKey.self] = newValue }
    }
}

/// The system switch; in a still render (screenshots), a drawn copy, because an offscreen NSSwitch has no accent.
struct RemoteSwitch: ToggleStyle {
    @Environment(\.remoteStillRender) private var still
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration c: Configuration) -> some View {
        if still {
            let h: CGFloat = size == .mini ? 16 : size == .small ? 18 : 22
            HStack {
                c.label
                Capsule()
                    .fill(c.isOn ? Color.accentColor : Color.primary.opacity(0.12))
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(c.isOn ? 0 : 0.08)))
                    .frame(width: h * 1.75, height: h)
                    .overlay(alignment: c.isOn ? .trailing : .leading) {
                        Circle().fill(.white).shadow(color: .black.opacity(0.25), radius: 0.5, y: 0.5).padding(1.5)
                    }
                    .opacity(enabled ? 1 : 0.5)
            }
        } else {
            Toggle(c).toggleStyle(.switch)
        }
    }
}
