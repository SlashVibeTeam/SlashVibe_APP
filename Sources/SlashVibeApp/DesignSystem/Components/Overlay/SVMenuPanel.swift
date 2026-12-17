import AppKit
import SwiftUI

/// The menu panel itself (`.db-pop`). A menu taller than `rowLimit` rows, or than the room the window leaves, scrolls inside the panel,
/// and opens with the selected item scrolled into view; a shorter menu keeps its natural height.
struct SVMenuPanel: View {
    let sections: [SVMenuSection]
    let close: () -> Void
    @Environment(\.svMenuMaxHeight) private var roomHeight
    @State private var contentHeight: CGFloat = 0

    /// Rows shown before the menu scrolls: the half row tells the reader there is more below.
    static let rowLimit: CGFloat = 10.5
    /// Design spec inner padding (`.db-pop`), before night scaling.
    private static let inset: CGFloat = 6

    var body: some View {
        let limit = min(nightScaled(Self.inset * 2 + SVMenuRow.height * Self.rowLimit), roomHeight ?? .infinity)
        let overflows = contentHeight > limit
        ScrollViewReader { reader in
            SVScrollView(corner: .container(radius: Theme.Radius.card)) {
                rows
                    .padding(.trailing, overflows ? Theme.Spacing.sm : 0)
                    .background(GeometryReader { proxy in
                        Color.clear
                            .onAppear { contentHeight = proxy.size.height }
                            .onChange(of: proxy.size.height) { contentHeight = $0 }
                    })
            }
            .frame(height: min(contentHeight, limit))
            // The first layout has no height yet, so the selected row is brought into view once the panel has measured itself.
            .onChange(of: overflows) { overflowing in
                guard overflowing, let selected else { return }
                reader.scrollTo(selected, anchor: .center)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingSurface(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private var selected: UUID? {
        sections.lazy.flatMap(\.items).first(where: \.isSelected)?.id
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: nightScaled(0)) {
            ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                if index > 0 {
                    Rectangle().fill(Theme.Colors.popoverLine).frame(height: 1)
                        .padding(.horizontal, Theme.Spacing.xs).padding(.vertical, Theme.Spacing.xs)
                        .accessibilityHidden(true)
                }
                if let title = section.title {
                    Text(title).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                        .padding(.horizontal, nightScaled(10)).padding(.top, nightScaled(6)).padding(.bottom, nightScaled(2))
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(section.items) { item in
                    SVMenuRow(item: item) {
                        close()
                        item.action()
                    }
                    .id(item.id)
                }
            }
        }
        .padding(nightScaled(Self.inset))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}


private struct SVMenuMaxHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}


extension EnvironmentValues {
    /// Height the window leaves for a menu on the roomier side of its trigger; set by `SVMenuLayer`, nil where a menu opens inline.
    var svMenuMaxHeight: CGFloat? {
        get { self[SVMenuMaxHeightKey.self] }
        set { self[SVMenuMaxHeightKey.self] = newValue }
    }
}
