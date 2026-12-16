import SwiftUI

/// The opacity mask of an `SVScrollView`: each edge that still hides content fades over
/// `SVScrollThumbGeometry.fadeLength`; an edge with nothing beyond it, content that fits, or an inactive surface stays
/// fully opaque. The mask paints no color, so it suits any surface underneath.
struct SVScrollEdgeFade: View {
    @ObservedObject var metrics: SVScrollMetrics
    let corner: SVScrollCorner
    /// False while scrolling is disabled or the surface has fallen back to the system scrollers.
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let geometry = metrics.snapshot.map {
            SVScrollThumbGeometry(corner: corner, width: SVScrollThumbGeometry.restWidth, viewportLength: $0.viewportLength,
                                  contentLength: $0.contentLength, offset: $0.offset)
        }
        let fadesTop = isActive && geometry?.fadesTop == true
        let fadesBottom = isActive && geometry?.fadesBottom == true
        let length = geometry?.fadeLength ?? 0
        VStack(spacing: 0) {
            band(fading: fadesTop, from: .top).frame(height: length)
            Color.black
            band(fading: fadesBottom, from: .bottom).frame(height: length)
        }
    }

    /// A gradient from transparent at the outer edge to opaque inward, covered by opaque black while that edge hides
    /// nothing; the cover's opacity is what animates.
    private func band(fading: Bool, from edge: UnitPoint) -> some View {
        ZStack {
            LinearGradient(colors: [.clear, .black], startPoint: edge, endPoint: edge == .top ? .bottom : .top)
            Color.black.opacity(fading ? 0 : 1)
                .animation(animation(revealing: fading), value: fading)
        }
    }

    private func animation(revealing: Bool) -> Animation? {
        guard !reduceMotion, !metrics.isFirstMeasurement else { return nil }
        return revealing ? OverlayMotion.popoverIn : OverlayMotion.popoverOut
    }
}
