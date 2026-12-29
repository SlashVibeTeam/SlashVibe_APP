import AppKit
import SwiftUI
import SlashVibeApplication

enum KeymapMenuID: Hashable {
    case scope
    case more
    case cell(KeymapTrigger)
}

/// Each dropdown trigger's frame in `nightCanvas` coordinates, where the window's menu layer places its popups.
struct KeymapMenuFrameKey: PreferenceKey {
    static let defaultValue: [KeymapMenuID: CGRect] = [:]
    static func reduce(value: inout [KeymapMenuID: CGRect], nextValue: () -> [KeymapMenuID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Read only when a popup opens, so it lives outside SwiftUI state: scrolling moves every frame and must not redraw the chapter.
@MainActor
final class KeymapTriggerFrames {
    var byID: [KeymapMenuID: CGRect] = [:]
}

extension View {
    func keymapMenuFrame(_ id: KeymapMenuID) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: KeymapMenuFrameKey.self, value: [id: proxy.frame(in: .named("nightCanvas"))])
        })
    }
}

struct KeymapMenuItem {
    let title: String
    var systemIcon: String? = nil
    var appIcon: String? = nil
    var detail: String = ""
    var isSelected = false
    var isEnabled = true
    let action: () -> Void
}

struct KeymapMenuSection {
    let title: String?
    let items: [KeymapMenuItem]
}

/// The dropdown of the prototype NextKeysMenu: a rounded overlay with a checkmark on the left and, on the right, the key where this action currently is; unselectable items are grayed out.
/// While open, Up/Down move the highlight and Return or Space select (Esc is closed by `SVModalEscapeAnchor`), and screen-reader focus enters the overlay.
/// A menu taller than the room the window leaves scrolls and opens at the current choice.
struct KeymapMenuPanel: View {
    let sections: [KeymapMenuSection]
    let width: CGFloat
    let label: String
    /// When opened by keyboard the currently selected item is highlighted on entry (or the first selectable one if none).
    let startsHighlighted: Bool
    let select: (KeymapMenuItem) -> Void
    let close: () -> Void

    @State private var highlighted: Int?
    @AccessibilityFocusState private var accessibilityFocus: Int?
    /// Room the window leaves on the roomier side of the trigger; a longer menu (many running apps) scrolls inside the panel.
    @Environment(\.svMenuMaxHeight) private var roomHeight
    @State private var contentHeight: CGFloat = 0

    static let rowHeight: CGFloat = 32
    static let titleHeight: CGFloat = 24
    static let separatorHeight: CGFloat = 9

    /// What `scrollTo` looks for. A type of its own: the section and row `ForEach`es below also identify their views by `Int`,
    /// counted within the menu and within each section, so a bare index could name another view.
    private struct RowID: Hashable {
        let index: Int
    }

    private var items: [KeymapMenuItem] { sections.flatMap(\.items) }

    /// Index in the flat list of the first item of each group.
    private var sectionStarts: [Int] {
        var starts: [Int] = []
        var next = 0
        for section in sections {
            starts.append(next)
            next += section.items.count
        }
        return starts
    }

    var body: some View {
        let limit = roomHeight ?? .infinity
        let overflows = contentHeight > limit
        ScrollViewReader { reader in
            SVScrollView(corner: .container(radius: Theme.Radius.card)) {
                rows
                    .padding(Theme.Spacing.xs)
                    // With the panel's and the row's padding this adds up to the corner's `thumbClearance`.
                    .padding(.trailing, overflows ? Theme.Spacing.md : 0)
                    .background(GeometryReader { proxy in
                        Color.clear
                            .onAppear { contentHeight = proxy.size.height }
                            .onChange(of: proxy.size.height) { contentHeight = $0 }
                    })
            }
            .frame(height: min(contentHeight, limit))
            // The first layout has no height yet, so the current choice is brought into view once the panel has measured itself.
            .onChange(of: overflows) { overflowing in
                guard overflowing, let index = highlighted ?? items.firstIndex(where: \.isSelected) else { return }
                reader.scrollTo(RowID(index: index), anchor: .center)
            }
            // Only the arrow keys scroll: the pointer highlights too, and scrolling then would move the rows under it.
            // Centered, because a row at the edge would lie in the scroll view's edge fade.
            .background(KeymapMenuKeyAnchor { key in
                let handled = handle(key)
                if overflows, key != .activate, let highlighted {
                    reader.scrollTo(RowID(index: highlighted), anchor: .center)
                }
                return handled
            })
        }
        .frame(width: width, alignment: .leading)
        .floatingSurface(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .background(SVModalEscapeAnchor(onEscape: close))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .onAppear {
            let start = items.firstIndex { $0.isSelected && $0.isEnabled } ?? items.firstIndex(where: \.isEnabled)
            if startsHighlighted { highlighted = start }
            // Move screen-reader focus only after the overlay is attached to the window, otherwise the screen reader cannot find the target.
            DispatchQueue.main.async { accessibilityFocus = start }
        }
    }

    private var rows: some View {
        let starts = sectionStarts
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sections.enumerated()), id: \.offset) { sectionIndex, section in
                if sectionIndex > 0 {
                    Rectangle().fill(Theme.Colors.popoverLine).frame(height: 1)
                        .padding(.horizontal, Theme.Spacing.xs).padding(.vertical, Theme.Spacing.xs)
                        .accessibilityHidden(true)
                }
                if let title = section.title {
                    Text(title).font(Typography.micro()).foregroundStyle(Theme.Colors.textMuted)
                        .padding(.horizontal, Theme.Spacing.sm).padding(.top, Theme.Spacing.xs)
                        .frame(height: nightScaled(Self.titleHeight), alignment: .bottomLeading)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(Array(section.items.enumerated()), id: \.offset) { itemIndex, item in
                    let index = starts[sectionIndex] + itemIndex
                    KeymapMenuRow(item: item, isHighlighted: highlighted == index) {
                        select(item)
                    } onHover: { hovering in
                        if hovering { highlighted = index } else if highlighted == index { highlighted = nil }
                    }
                    .accessibilityFocused($accessibilityFocus, equals: index)
                    .id(RowID(index: index))
                }
            }
        }
    }

    /// Returning true means this key is handled by the dropdown.
    private func handle(_ key: KeymapMenuKey) -> Bool {
        let enabled = items.indices.filter { items[$0].isEnabled }
        guard !enabled.isEmpty else { return key != .activate }
        switch key {
        case .down:
            highlighted = highlighted.flatMap { current in enabled.first { $0 > current } } ?? highlighted ?? enabled.first
        case .up:
            highlighted = highlighted.flatMap { current in enabled.last { $0 < current } } ?? highlighted ?? enabled.last
        case .activate:
            guard let highlighted, items[highlighted].isEnabled else { return false }
            select(items[highlighted])
            return true
        }
        accessibilityFocus = highlighted
        return true
    }
}

struct KeymapMenuRow: View {
    let item: KeymapMenuItem
    let isHighlighted: Bool
    let action: () -> Void
    let onHover: (Bool) -> Void

    private var isFilled: Bool { item.isSelected || (isHighlighted && item.isEnabled) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.sm) {
                Group {
                    if item.isSelected {
                        // Day mode does not use neon green: contrast on a white background is insufficient.
                        Image(systemName: "checkmark").font(Typography.symbol(.micro, .semibold))
                            .foregroundStyle(Theme.Colors.accent)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: nightScaled(14))
                if let systemIcon = item.systemIcon {
                    Image(systemName: systemIcon).font(Typography.symbol(.micro)).frame(width: nightScaled(15))
                }
                if let appIcon = item.appIcon {
                    KeymapAppIcon(bundleID: appIcon, size: 15)
                }
                Text(item.title).font(Typography.control()).lineLimit(1)
                Spacer(minLength: nightScaled(8))
                if !item.detail.isEmpty {
                    Text(item.detail).font(Typography.caption()).lineLimit(1)
                        // On the highlight background textMuted is only about 3.7:1 at night, so change to textSecondary.
                        .foregroundStyle(!item.isEnabled ? Theme.Colors.ink4 : isFilled ? Theme.Colors.textSecondary : Theme.Colors.textMuted)
                }
            }
            .foregroundStyle(item.isEnabled ? Theme.Colors.textPrimary : Theme.Colors.ink4)
            .padding(.horizontal, Theme.Spacing.sm)
            .frame(height: nightScaled(KeymapMenuPanel.rowHeight))
            .background(isFilled ? Theme.Colors.hoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
        .disabled(!item.isEnabled)
        .onHover(perform: onHover)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .accessibilityValue(item.detail)
    }
}

enum KeymapMenuKey {
    case up, down, activate
}

/// While the dropdown is open, intercept Up/Down, Return, and Space of the same window. The dropdown does not grab SwiftUI focus (macOS 13 has no `onKeyPress`),
/// and registers a local keyboard monitor only when attached to the window, unregistering as soon as it leaves the window. Keys with ⌘⌥⌃ or during input-method composition are not handled.
struct KeymapMenuKeyAnchor: NSViewRepresentable {
    let onKey: (KeymapMenuKey) -> Bool

    func makeNSView(context: Context) -> KeymapMenuKeyAnchorView {
        let view = KeymapMenuKeyAnchorView()
        view.onKey = onKey
        return view
    }

    func updateNSView(_ view: KeymapMenuKeyAnchorView, context: Context) {
        view.onKey = onKey
    }

    static func dismantleNSView(_ view: KeymapMenuKeyAnchorView, coordinator: ()) {
        view.stopMonitoring()
    }
}

final class KeymapMenuKeyAnchorView: NSView {
    var onKey: ((KeymapMenuKey) -> Bool)?
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopMonitoring()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let consumed = MainActor.assumeIsolated { self.consumes(event) }
            return consumed ? nil : event
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func consumes(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil,
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        else { return false }
        if let client = window.firstResponder as? NSTextInputClient, client.hasMarkedText() { return false }
        let key: KeymapMenuKey
        switch event.keyCode {
        case 125: key = .down
        case 126: key = .up
        case 36, 76, 49: key = .activate
        default: return false
        }
        return onKey?(key) ?? false
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The opener of the dropdown (scope, "⋯", cell): focusable with Tab, opened with Return or Space; the focus ring follows the design system (2px neon green).
/// `onKeyPress` and takeover-capable focus styles exist only from macOS 14; on macOS 13 it can only be opened with the mouse, and after opening it is keyboard-operable.
extension View {
    @ViewBuilder
    func keymapMenuTrigger(_ id: KeymapMenuID, focus: FocusState<KeymapMenuID?>.Binding, cornerRadius: CGFloat,
                           enabled: Bool = true, activate: @escaping () -> Void) -> some View {
        if #available(macOS 14.0, *) {
            self
                .focusable(enabled, interactions: .activate)
                .focused(focus, equals: id)
                .focusEffectDisabled()
                .onKeyPress(keys: [.return, .space]) { _ in
                    activate()
                    return .handled
                }
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius + 2, style: .continuous)
                        .strokeBorder(Theme.Colors.accentFill, lineWidth: 2)
                        .padding(-3)
                        .opacity(focus.wrappedValue == id ? 1 : 0)
                        .allowsHitTesting(false)
                }
        } else {
            self
        }
    }
}
