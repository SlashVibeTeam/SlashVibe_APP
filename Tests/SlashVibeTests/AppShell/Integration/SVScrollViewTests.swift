import AppKit
import SwiftUI
import Testing
@testable import SlashVibeApp

/// An `SVScrollView` in a real window, over the `NSScrollView` SwiftUI builds for it: no system scroller under any
/// system setting, the design-system thumb and edge fade drawn from the scroll position it reads (none while scrolling
/// is disabled).
@Suite(.serialized)
@MainActor
struct SVScrollViewTests {
    private static let canvas = CGSize(width: 300, height: 200)
    private static let contentLength: CGFloat = 1200

    @Test
    func overflowingScrollViewDrawsNoSystemScrollerAndKeepsTheFullWidth() async throws {
        let window = makeWindow()
        defer { window.orderOut(nil) }
        let scrollView = try await requireScrollView(in: window)

        #expect(!scrollView.hasVerticalScroller)
        #expect(scrollView.contentView.frame.width == Self.canvas.width)
    }

    @Test
    func scrollingShowsTheThumbOnTheTrailingEdge() async throws {
        let window = makeWindow()
        defer { window.orderOut(nil) }
        let scrollView = try await requireScrollView(in: window)
        let offset: CGFloat = 500
        let thumb = try #require(SVScrollThumbGeometry(
            corner: .window, width: SVScrollThumbGeometry.restWidth, viewportLength: Self.canvas.height,
            contentLength: Self.contentLength, offset: offset).thumbFrame(scrollViewWidth: Self.canvas.width))
        let center = CGPoint(x: thumb.midX, y: thumb.midY)

        // Hidden at rest, unless the pointer happens to sit over the window and so has entered the scroll area.
        if !window.frame.contains(NSEvent.mouseLocation) {
            #expect(try brightness(of: window, at: center) < 0.1)
        }

        scroll(scrollView, to: offset)

        await eventuallyHolds("the thumb shows at the scroll position after a scroll") { @MainActor in
            ((try? self.brightness(of: window, at: center)) ?? 0) > 0.3
        }
    }

    @Test
    func disabledScrollingDrawsNoThumbAndNoEdgeFade() async throws {
        // An enabled twin scrolled the same way shows when the chrome would have been drawn by now.
        let enabled = makeWindow(SVScrollView { Color.white.frame(height: Self.contentLength) })
        let disabled = makeWindow(SVScrollView { Color.white.frame(height: Self.contentLength) }.scrollDisabled(true))
        defer {
            enabled.orderOut(nil)
            disabled.orderOut(nil)
        }
        let offset: CGFloat = 500
        for window in [enabled, disabled] {
            scroll(try await requireScrollView(in: window), to: offset)
        }
        let thumb = try #require(SVScrollThumbGeometry(
            corner: .window, width: SVScrollThumbGeometry.restWidth, viewportLength: Self.canvas.height,
            contentLength: Self.contentLength, offset: offset).thumbFrame(scrollViewWidth: Self.canvas.width))
        let thumbCenter = CGPoint(x: thumb.midX, y: thumb.midY)
        // Content goes on past the bottom edge: a fading edge lets the black window show through.
        let bottomEdge = CGPoint(x: Self.canvas.width / 2, y: Self.canvas.height - 1)

        try #require(await eventuallyHolds("the enabled twin draws its thumb and bottom edge fade") { @MainActor in
            ((try? self.brightness(of: enabled, at: thumbCenter)) ?? 1) < 0.95
                && ((try? self.brightness(of: enabled, at: bottomEdge)) ?? 1) < 0.5
        })
        #expect(try brightness(of: disabled, at: thumbCenter) > 0.95)
        #expect(try brightness(of: disabled, at: bottomEdge) > 0.95)
    }

    // MARK: - Helpers

    private func makeWindow() -> NSWindow {
        makeWindow(SVScrollView { Color.clear.frame(height: Self.contentLength) })
    }

    private func makeWindow(_ content: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.canvas),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: content
            .frame(width: Self.canvas.width, height: Self.canvas.height)
            .background(Color.black)
            .appLockedAppearance())
        window.orderFrontRegardless()
        return window
    }

    private func scroll(_ scrollView: NSScrollView, to offset: CGFloat) {
        let clip = scrollView.contentView
        guard let document = scrollView.documentView else { return }
        let y = document.isFlipped ? offset : document.frame.height - clip.bounds.height - offset
        clip.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    private func requireScrollView(in window: NSWindow) async throws -> NSScrollView {
        let laidOut = { @MainActor () -> NSScrollView? in
            let scrollView = window.contentView.flatMap(Self.firstScrollView)
            return scrollView?.documentView?.frame.height == Self.contentLength ? scrollView : nil
        }
        await eventuallyHolds("SwiftUI builds an NSScrollView for the SVScrollView") { @MainActor in laidOut() != nil }
        return try #require(laidOut())
    }

    private static func firstScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        return view.subviews.lazy.compactMap(firstScrollView).first
    }

    /// Brightness of the window's content at `point`, in points from the top-leading corner.
    private func brightness(of window: NSWindow, at point: CGPoint) throws -> CGFloat {
        let image = try snapshot(of: window)
        let scale = CGFloat(image.pixelsWide) / Self.canvas.width
        let color = try #require(image.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.usingColorSpace(.sRGB))
        return (color.redComponent + color.greenComponent + color.blueComponent) / 3
    }

    private func snapshot(of window: NSWindow) throws -> NSBitmapImageRep {
        let view = try #require(window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }
}
