import SlashVibeDomain
import SwiftUI

/// A plugin's output lines in the Output tab's log box: monospace, stderr in the error color, selectable, long lines
/// wrapped. The box scrolls on its own, opens at the newest line and stays there while it shows it; scrolled back, it
/// stays where the user left it. The caller sets its height.
struct PluginLogLines: View {
    let lines: [DevicePluginLogLine]

    /// The log box: the scroll thumb runs at its corner's radius, inside it.
    private static let corner = SVScrollCorner.container(radius: Theme.Radius.control)

    var body: some View {
        Group {
            if lines.isEmpty {
                Text(CreatorCopy.pluginsLogEmpty)
                    .font(Typography.caption())
                    .foregroundStyle(Theme.Colors.textMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SVScrollView(corner: Self.corner, pinsToEnd: true) {
                    LazyVStack(alignment: .leading, spacing: nightScaled(2)) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line.text)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(line.isError ? Theme.Colors.error : Theme.Colors.textSecondary)
                        }
                    }
                    .font(Typography.mono())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.leading, .vertical], Theme.Spacing.md)
                    // The scroll thumb runs inside the log box: the lines keep clear of it at its widest.
                    .padding(.trailing, max(Theme.Spacing.md, Self.corner.thumbClearance))
                }
            }
        }
        .background(Theme.Colors.mainBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }
}
