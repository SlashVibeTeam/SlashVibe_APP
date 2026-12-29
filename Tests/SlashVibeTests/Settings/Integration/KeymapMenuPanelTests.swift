import AppKit
import SwiftUI
import Testing
@testable import SlashVibeApp

/// A Buttons dropdown on the window's menu layer, with more choices than the window has room for.
@Suite(.serialized)
@MainActor
struct KeymapMenuPanelTests {
    private static let canvas = CGSize(width: 480, height: 400)
    private static let choiceCount = 40

    @Test(.bug(id: "keymap-menu-taller-than-window", "With many apps running, the choices past the window's edge could not be seen or clicked"))
    func aMenuWithMoreChoicesThanFitStaysInTheWindowAndOpensAtTheCurrentChoice() async {
        let menu = openMenu(selected: 30)
        defer { menu.window.orderOut(nil) }

        await eventuallyHolds("the whole menu is inside the window") { @MainActor in
            menu.panelFrame.height > nightScaled(KeymapMenuPanel.rowHeight)
                && CGRect(origin: .zero, size: Self.canvas).insetBy(dx: -0.5, dy: -0.5).contains(menu.panelFrame)
        }
        await eventuallyHolds("the current choice is in the visible part of the menu") { @MainActor in
            Self.shows(choice: 30, in: menu.window)
        }
    }

    @Test
    func arrowKeysKeepTheHighlightedChoiceInView() async throws {
        let menu = openMenu(selected: nil)
        defer { menu.window.orderOut(nil) }
        try #require(await eventuallyHolds("the menu opens at its first choices") { @MainActor in
            Self.shows(choice: 1, in: menu.window)
        })

        // The first press highlights choice 0.
        for _ in 0...25 { NSApp.sendEvent(try keyDown(125, "\u{F701}", in: menu.window)) }
        try #require(await eventuallyHolds("the choice highlighted with Down is in the visible part of the menu") { @MainActor in
            Self.shows(choice: 25, in: menu.window)
        })

        for _ in 0..<23 { NSApp.sendEvent(try keyDown(126, "\u{F700}", in: menu.window)) }
        await eventuallyHolds("the choice highlighted with Up is in the visible part of the menu") { @MainActor in
            Self.shows(choice: 2, in: menu.window)
        }

        NSApp.sendEvent(try keyDown(36, "\r", in: menu.window))
        #expect(menu.picked == "Choice 2")
    }

    // MARK: - Helpers

    @MainActor
    private final class OpenMenu {
        let window: NSWindow
        /// The panel in the window's content, from the top-leading corner.
        var panelFrame = CGRect.zero
        var picked: String?

        init(window: NSWindow) { self.window = window }
    }

    /// Laid out like the app list: one choice, a line, the many, a line, one choice.
    private func openMenu(selected: Int?) -> OpenMenu {
        let host = SVMenuHost()
        // The pointer highlights the row under it: open the window away from it.
        let originX: CGFloat = NSEvent.mouseLocation.x < Self.canvas.width + 20 ? Self.canvas.width + 40 : 0
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: originX, y: 0), size: Self.canvas),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: SVMenuLayer(host: host)
            .frame(width: Self.canvas.width, height: Self.canvas.height)
            .coordinateSpace(name: "nightCanvas")
            .appLockedAppearance())
        window.orderFrontRegardless()
        let menu = OpenMenu(window: window)
        let choices = (0..<Self.choiceCount).map { index in
            KeymapMenuItem(title: "Choice \(index)", isSelected: index == selected) {}
        }
        let sections = [Array(choices.prefix(1)), Array(choices.dropFirst().dropLast()), Array(choices.suffix(1))]
            .map { KeymapMenuSection(title: nil, items: $0) }
        host.present(anchor: CGRect(x: 40, y: 40, width: 200, height: 30), width: 280, edge: .leading, label: "Choices") { dismiss in
            KeymapMenuPanel(sections: sections, width: 280, label: "Choices", startsHighlighted: false,
                            select: { [weak menu] in menu?.picked = $0.title }, close: dismiss)
                .background(GeometryReader { [weak menu] proxy in
                    Color.clear
                        .onAppear { [weak menu] in menu?.panelFrame = proxy.frame(in: .named("nightCanvas")) }
                        .onChange(of: proxy.frame(in: .named("nightCanvas"))) { [weak menu] in menu?.panelFrame = $0 }
                })
        }
        return menu
    }

    /// Whether the whole row of a choice in the middle section lies in the visible part of the menu's scroll area.
    /// The rows are equally high, and what lies above that section is as high as what lies below it.
    private static func shows(choice: Int, in window: NSWindow) -> Bool {
        guard let scrollView = window.contentView.flatMap(firstScrollView), let document = scrollView.documentView else { return false }
        let visible = scrollView.documentVisibleRect
        let length = document.frame.height
        let offset = document.isFlipped ? visible.minY : length - visible.maxY
        let rowHeight = nightScaled(KeymapMenuPanel.rowHeight)
        let top = (length - CGFloat(choiceCount - 2) * rowHeight) / 2 + CGFloat(choice - 1) * rowHeight
        return top >= offset - 0.5 && top + rowHeight <= offset + visible.height + 0.5
    }

    private static func firstScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        return view.subviews.lazy.compactMap(firstScrollView).first
    }

    private func keyDown(_ keyCode: UInt16, _ characters: String, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
    }
}
