import SwiftUI

/// Mapping table cell: default values have a transparent background with light text; "empty" has a dashed border with gray text; changed ones have green text and a green border; unchanged cells under a per-app scope say only "Follows all apps".
/// After clicking, the chapter draws `KeymapMenuPanel` on the upper layer.
struct KeymapCell: View {
    enum Style { case regular, empty, changed, inherited }

    let value: String
    let style: Style
    let isOpen: Bool
    let accessibilityLabel: String
    let enabled: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Theme.Spacing.sm) {
                Text(value).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: nightScaled(4))
                SVIcon(asset: "V2ChevronDown", size: nightScaled(12)).foregroundStyle(Theme.Colors.textMuted)
            }
            .font(Typography.control(style == .changed ? .medium : .regular))
            .foregroundStyle(foreground)
            .padding(.leading, Theme.Spacing.sm).padding(.trailing, Theme.Spacing.sm).padding(.vertical, Theme.Spacing.xs)
            .frame(maxWidth: .infinity)
            .overlay(border)
            .overlay {
                if isOpen {
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Colors.textSecondary, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(value)
    }

    private var foreground: Color {
        switch style {
        case .regular: Theme.Colors.textSecondary
        case .empty, .inherited: Theme.Colors.textMuted
        // In day mode `accent` is black text: neon-green text on a white background has a contrast of only about 1.3:1.
        case .changed: Theme.Colors.accent
        }
    }

    @ViewBuilder
    private var border: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        switch style {
        case .regular: shape.stroke(Theme.Colors.nightBorder, lineWidth: 1)
        case .empty: shape.strokeBorder(Theme.Colors.nightBorder, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        case .changed: shape.stroke(Theme.Colors.accentOutlineBorder.opacity(0.45), lineWidth: 1)
        case .inherited: shape.stroke(Color.clear, lineWidth: 1)
        }
    }
}
