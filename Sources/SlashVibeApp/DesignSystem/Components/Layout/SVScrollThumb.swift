import SwiftUI

/// The design-system scroll thumb of an `SVScrollView`, laid over its top-trailing corner. Hidden at rest; it fades in
/// when the content scrolls or the pointer enters the scroll area and fades out `OverlayMotion.scrollThumbHideDelay`
/// after the last of these, unless the pointer is on it or drags it. It widens while the pointer is on it and can be
/// dragged; the track does not page, so only the thumb takes the pointer and a click beside it reaches the content.
/// Drawn only while the content overflows.
struct SVScrollThumb: View {
    @ObservedObject var metrics: SVScrollMetrics
    let corner: SVScrollCorner
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var recentlyActive = false
    @State private var hovering = false
    /// The content offset when a drag on the thumb began; SwiftUI clears it when the drag ends or is cancelled.
    @GestureState private var dragStartOffset: CGFloat?
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        let isActive = hovering || dragStartOffset != nil
        let geometry = metrics.snapshot.map {
            SVScrollThumbGeometry(
                corner: corner, width: isActive ? SVScrollThumbGeometry.activeWidth : SVScrollThumbGeometry.restWidth,
                viewportLength: $0.viewportLength, contentLength: $0.contentLength, offset: $0.offset)
        }
        let overflows = geometry?.overflows == true
        // The state lives on this root, which stays while the thumb itself comes and goes with the overflow.
        ZStack(alignment: .topTrailing) {
            Color.clear.frame(width: 0, height: 0)
            if let geometry, overflows {
                thumb(geometry, isActive: isActive)
            }
        }
        .onChange(of: metrics.activity) { _ in
            if overflows { reveal() }
        }
        .onChange(of: overflows) { overflowing in
            if !overflowing { reset() }
        }
        .onDisappear(perform: reset)
        .accessibilityHidden(true)
    }

    private func thumb(_ geometry: SVScrollThumbGeometry, isActive: Bool) -> some View {
        let isVisible = recentlyActive || isActive
        return Capsule()
            .fill(Theme.Colors.scrollThumb)
            .frame(width: geometry.width, height: geometry.thumbLength)
            // The pointer and a drag land on the thumb and a little either side of it, never on the rest of the track.
            .frame(width: SVScrollThumbGeometry.hitWidth)
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                if !inside { scheduleHide() }
            }
            .gesture(drag(geometry))
            .offset(y: geometry.thumbMinY)
            .frame(width: SVScrollThumbGeometry.hitWidth, height: geometry.viewportLength, alignment: .top)
            // The overlay is aligned top-trailing: move the column's center onto the centerline.
            .offset(x: SVScrollThumbGeometry.hitWidth / 2 - geometry.centerlineInset)
            .opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
            .animation(animation(revealing: isActive), value: isActive)
            .animation(animation(revealing: isVisible), value: isVisible)
    }

    /// Global coordinates: the thumb moves under the pointer while it is dragged, so a local translation would feed back.
    private func drag(_ geometry: SVScrollThumbGeometry) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($dragStartOffset) { value, start, _ in
                let origin = start ?? geometry.offset
                start = origin
                metrics.scroll(toOffset: geometry.offset(movingThumbBy: value.translation.height, from: origin))
            }
            .onEnded { _ in scheduleHide() }
    }

    private func reveal() {
        recentlyActive = true
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: OverlayMotion.scrollThumbHideDelay)
            guard !Task.isCancelled else { return }
            recentlyActive = false
        }
    }

    /// The content fits again or the thumb leaves the screen: whatever showed it no longer applies, and no hover-out
    /// or drag end will arrive to clear it.
    private func reset() {
        hideTask?.cancel()
        hideTask = nil
        recentlyActive = false
        hovering = false
    }

    private func animation(revealing: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return revealing ? OverlayMotion.popoverIn : OverlayMotion.popoverOut
    }
}
