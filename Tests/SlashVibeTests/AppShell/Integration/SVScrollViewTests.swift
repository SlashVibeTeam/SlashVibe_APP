import AppKit
import SwiftUI
import Testing
@testable import SlashVibeApp

/// An `SVScrollView` in a real window, over the `NSScrollView` SwiftUI builds for it: no system scroller under any
/// system setting, the design-system thumb and edge fade drawn from the scroll position it reads (none while scrolling
/// is disabled), and a view pinned to its end following new content.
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

    @Test
    func pinnedScrollViewOpensAtTheEndFollowsNewContentThereAndLeavesAScrolledBackViewWhereItIs() async throws {
        let pinned = { (length: CGFloat) in
            SVScrollView(pinsToEnd: true) { Color.clear.frame(height: length) }
                .frame(width: Self.canvas.width, height: Self.canvas.height)
        }
        let host = NSHostingView(rootView: pinned(Self.contentLength))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.canvas),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let scrollView = try await requireScrollView(in: window)

        try #require(await eventuallyHolds("it opens showing the end") { @MainActor in
            abs(self.offset(of: scrollView) - (Self.contentLength - Self.canvas.height)) < 1
        })

        host.rootView = pinned(Self.contentLength + 300)
        try #require(await eventuallyHolds("new content at the end comes into view") { @MainActor in
            abs(self.offset(of: scrollView) - (Self.contentLength + 300 - Self.canvas.height)) < 1
        })

        // A scroll that is not a wheel event is read on a later pass of the main queue, like the size change after it.
        scroll(scrollView, to: 300)
        await nextMainQueuePass()
        host.rootView = pinned(Self.contentLength + 600)
        host.layoutSubtreeIfNeeded()
        #expect(scrollView.documentView?.frame.height == Self.contentLength + 600)
        await nextMainQueuePass()
        #expect(abs(offset(of: scrollView) - 300) < 1)
    }

    /// Layout can move a pinned view off its end while its content changes length. `NSApp.currentEvent` still holds the last
    /// wheel event long after that scroll, and must not make the move count as the user scrolling back.
    @Test(arguments: [(secondsSinceWheel: 5.0, staysAtTheEnd: true), (secondsSinceWheel: 0.0, staysAtTheEnd: false)])
    func pinnedScrollViewMovedDuringLayoutLeavesItsEndOnlyForAWheelScrollHappeningNow(
        secondsSinceWheel: Double, staysAtTheEnd: Bool
    ) async throws {
        let pinned = { (length: CGFloat) in
            SVScrollView(pinsToEnd: true) { Color.clear.frame(height: length) }
                .frame(width: Self.canvas.width, height: Self.canvas.height)
        }
        let host = NSHostingView(rootView: pinned(Self.contentLength))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.canvas),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let scrollView = try await requireScrollView(in: window)
        let end = Self.contentLength - Self.canvas.height
        try #require(await eventuallyHolds("it opens showing the end") { @MainActor in
            abs(self.offset(of: scrollView) - end) < 1
        })

        // The content grows and the clip view moves in one pass of the main queue, before the marker reads either.
        try makeWheelEventCurrent(secondsAgo: secondsSinceWheel)
        host.rootView = pinned(Self.contentLength + 300)
        host.layoutSubtreeIfNeeded()
        #expect(scrollView.documentView?.frame.height == Self.contentLength + 300)
        scroll(scrollView, to: end - 40)
        await nextMainQueuePass()

        #expect(abs(offset(of: scrollView) - (staysAtTheEnd ? end + 300 : end - 40)) < 1)
    }

    // MARK: - Helpers

    /// Leaves a wheel event as `NSApp.currentEvent`, the way AppKit does after handling one.
    private func makeWheelEventCurrent(secondsAgo: Double) throws {
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        wheel.timestamp = CGEventTimestamp((ProcessInfo.processInfo.systemUptime - secondsAgo) * 1_000_000_000)
        NSApp.postEvent(try #require(NSEvent(cgEvent: wheel)), atStart: true)
        _ = NSApp.nextEvent(matching: .scrollWheel, until: .distantPast, inMode: .default, dequeue: true)
        let current = try #require(NSApp.currentEvent)
        try #require(current.type == .scrollWheel)
        try #require(abs(ProcessInfo.processInfo.systemUptime - current.timestamp - secondsAgo) < 0.05)
    }

    private func nextMainQueuePass() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func offset(of scrollView: NSScrollView) -> CGFloat {
        guard let document = scrollView.documentView else { return 0 }
        let visible = scrollView.documentVisibleRect
        return document.isFlipped ? visible.minY : document.frame.height - visible.maxY
    }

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
