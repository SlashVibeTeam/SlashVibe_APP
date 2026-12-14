import AppKit
import SwiftUI

struct KeymapAppIcon: View {
    let bundleID: String
    let size: CGFloat

    var body: some View {
        Group {
            if let image = KeymapAppNames.icon(for: bundleID) {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                Image(systemName: "app.dashed").font(Typography.symbol(.caption)).foregroundStyle(Theme.Colors.textMuted)
            }
        }
        .frame(width: nightScaled(size), height: nightScaled(size))
        .accessibilityHidden(true)
    }
}
