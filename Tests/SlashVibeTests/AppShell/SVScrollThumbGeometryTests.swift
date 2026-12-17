import CoreGraphics
import Testing
@testable import SlashVibeApp

/// The scroll thumb's place and the edge fades, as `SVScrollView` draws them for one scroll position.
@Suite("SVScrollThumbGeometry")
struct SVScrollThumbGeometryTests {
    private static let scrollViewWidth: CGFloat = 300
    private static let corners: [SVScrollCorner] = [
        .window, .dialog, .container(radius: Theme.Radius.card, trailingOutset: Theme.Spacing.md),
    ]

    @Test(arguments: corners)
    func thumbCapSharesTheContainerCornerCenterAtEachEndOfTravel(corner: SVScrollCorner) throws {
        for width in [SVScrollThumbGeometry.restWidth, SVScrollThumbGeometry.activeWidth] {
            let top = try #require(geometry(corner, width: width, offset: 0).thumbFrame(scrollViewWidth: Self.scrollViewWidth))
            let bottom = try #require(geometry(corner, width: width, offset: 800).thumbFrame(scrollViewWidth: Self.scrollViewWidth))
            let containerTrailingEdge = Self.scrollViewWidth + corner.trailingOutset

            // The corner's center lies `radius` inside the container's trailing edge and, vertically, `radius` from
            // the scroll area's top and bottom; the cap's center is half the thumb width in from its end.
            for frame in [top, bottom] {
                #expect(abs(containerTrailingEdge - frame.midX - corner.radius) < 0.001)
            }
            #expect(abs(top.minY + width / 2 - corner.radius) < 0.001)
            #expect(abs(bottom.maxY - width / 2 - (200 - corner.radius)) < 0.001)
        }
    }

    @Test
    func dialogThumbRunsInTheCardPaddingAndCoversNoContent() throws {
        let frame = try #require(geometry(.dialog, width: SVScrollThumbGeometry.activeWidth, offset: 0)
            .thumbFrame(scrollViewWidth: Self.scrollViewWidth))
        #expect(frame.minX >= Self.scrollViewWidth)
    }

    @Test
    func thumbLengthAndPositionFollowTheViewportShareOfTheContent() {
        let corner = SVScrollCorner.container(radius: Theme.Radius.card)
        let middle = geometry(corner, width: SVScrollThumbGeometry.restWidth, viewport: 200, content: 800, offset: 300)
        let track = 200 - 2 * middle.trackInset
        // A quarter of the content is in view: the thumb is a quarter of the track, halfway along it.
        #expect(abs(middle.thumbLength - track / 4) < 0.001)
        #expect(abs(middle.thumbMinY - (middle.trackInset + (track - middle.thumbLength) / 2)) < 0.001)

        let long = geometry(corner, width: SVScrollThumbGeometry.restWidth, viewport: 200, content: 100_000, offset: 0)
        #expect(long.thumbLength == SVScrollThumbGeometry.minLength)

        // Dragging the thumb over its whole travel scrolls over the whole content.
        #expect(abs(middle.offset(movingThumbBy: middle.travel, from: 0) - 600) < 0.001)
    }

    @Test(arguments: [CGFloat(200), 200.3, 120])
    func contentThatFitsDrawsNoThumbAndNoFade(content: CGFloat) {
        let fitting = geometry(.window, width: SVScrollThumbGeometry.restWidth, viewport: 200, content: content, offset: 0)
        #expect(fitting.thumbFrame(scrollViewWidth: Self.scrollViewWidth) == nil)
        #expect(!fitting.fadesTop)
        #expect(!fitting.fadesBottom)
    }

    @Test(arguments: [(CGFloat(0), false, true), (400, true, true), (800, true, false)])
    func onlyTheEdgeThatHidesContentFades(offset: CGFloat, fadesTop: Bool, fadesBottom: Bool) {
        let fade = geometry(.window, width: SVScrollThumbGeometry.restWidth, offset: offset)
        #expect(fade.fadesTop == fadesTop)
        #expect(fade.fadesBottom == fadesBottom)
        #expect(fade.fadeLength == Theme.Layout.scrollEdgeFade)

        // A short viewport fades over at most a quarter of its length.
        let short = geometry(.window, width: SVScrollThumbGeometry.restWidth, viewport: 40, content: 400, offset: offset)
        #expect(short.fadeLength == 10)
    }

    private func geometry(_ corner: SVScrollCorner, width: CGFloat, viewport: CGFloat = 200, content: CGFloat = 1000,
                          offset: CGFloat) -> SVScrollThumbGeometry {
        SVScrollThumbGeometry(corner: corner, width: width, viewportLength: viewport, contentLength: content, offset: offset)
    }
}
