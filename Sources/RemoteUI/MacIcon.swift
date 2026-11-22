import SwiftUI
import Shared

/// The icon choice for one paired Mac: "Automatic (<detected>)" first, then the six kinds, each with its icon. A nil
/// selection is automatic. Plain rows (not a Picker menu), so it shows in a popover and renders in screenshots.
public struct MacIconPicker: View {
    let name: String
    let detected: MacKind
    let selection: MacKind?
    let choose: (MacKind?) -> Void

    public init(name: String, detected: MacKind, selection: MacKind?, choose: @escaping (MacKind?) -> Void) {
        self.name = name; self.detected = detected; self.selection = selection; self.choose = choose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Icon for \(name)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            IconChoiceRow(symbol: detected.symbol, title: "Automatic (\(detected.displayName))", selected: selection == nil) {
                choose(nil)
            }
            Divider().padding(.vertical, 3).padding(.horizontal, 8)
            ForEach(MacKind.allCases, id: \.self) { k in
                IconChoiceRow(symbol: k.symbol, title: k.displayName, selected: selection == k) { choose(k) }
            }
        }
        .padding(8)
        .frame(width: 240, alignment: .leading)
    }
}

struct IconChoiceRow: View {
    let symbol: String
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text(title).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(hover ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
