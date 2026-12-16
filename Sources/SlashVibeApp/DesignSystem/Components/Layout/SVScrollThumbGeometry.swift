import CoreGraphics

/// Where the scroll thumb sits and which edges fade, for one scroll position of a vertical `SVScrollView`.
///
/// The thumb's centerline lies `corner.radius` inside the container's trailing edge and its ends are inset from the
/// scroll view's top and bottom by `radius - width / 2`, so at either end of its travel the cap's center coincides
/// with the container corner's center. Below `Theme.Spacing.xxs` the inset is clamped and the cap is no longer exactly
/// concentric.
struct SVScrollThumbGeometry: Equatable {
    /// Thumb width while it shows.
    static let restWidth = nightScaled(4)
    /// Thumb width while the pointer is over it or drags it.
    static let activeWidth = nightScaled(8)
    /// Width of the column around the centerline that takes the pointer.
    static let hitWidth = nightScaled(12)
    /// The thumb never gets shorter than this, however long the content.
    static let minLength = nightScaled(24)
    /// Overflow or travel smaller than this is rounding, not content to scroll to.
    static let tolerance: CGFloat = 0.5

    let corner: SVScrollCorner
    let width: CGFloat
    let viewportLength: CGFloat
    let contentLength: CGFloat
    let offset: CGFloat

    /// How far the content can scroll.
    var overflow: CGFloat { max(0, contentLength - viewportLength) }
    var overflows: Bool { overflow > Self.tolerance }

    /// The offset held within the scrollable range: rubber-banding past either end pins the thumb to that end.
    private var clampedOffset: CGFloat { min(max(offset, 0), overflow) }

    /// Content is hidden above the viewport.
    var fadesTop: Bool { overflows && offset > Self.tolerance }
    /// Content is hidden below the viewport.
    var fadesBottom: Bool { overflows && offset < overflow - Self.tolerance }
    /// Length of each edge fade band: a short viewport fades over at most a quarter of its length.
    var fadeLength: CGFloat { max(0, min(Theme.Layout.scrollEdgeFade, viewportLength / 4)) }

    /// Distance from the scroll view's top and bottom to the ends of the thumb's travel.
    var trackInset: CGFloat { max(corner.radius - width / 2, Theme.Spacing.xxs) }
    /// Distance from the scroll view's trailing edge in to the thumb's centerline; negative when the centerline lies
    /// outside the scroll view, in the container's padding.
    var centerlineInset: CGFloat { corner.radius - corner.trailingOutset }

    private var trackLength: CGFloat { max(0, viewportLength - 2 * trackInset) }

    /// The thumb's share of the track matches the viewport's share of the content.
    var thumbLength: CGFloat {
        guard contentLength > 0 else { return trackLength }
        return min(trackLength, max(Self.minLength, trackLength * viewportLength / contentLength))
    }

    /// How far the thumb's top can move along the track.
    var travel: CGFloat { max(0, trackLength - thumbLength) }

    /// Top of the thumb, measured from the scroll view's top.
    var thumbMinY: CGFloat {
        guard overflows else { return trackInset }
        return trackInset + travel * clampedOffset / overflow
    }

    /// The thumb in the scroll view's coordinates (origin top-leading); nil while the content fits.
    func thumbFrame(scrollViewWidth: CGFloat) -> CGRect? {
        guard overflows else { return nil }
        let centerX = scrollViewWidth - centerlineInset
        return CGRect(x: centerX - width / 2, y: thumbMinY, width: width, height: thumbLength)
    }

    /// The content offset that moving the thumb by `distance` along the track reaches from `startOffset`, held within
    /// the scrollable range.
    func offset(movingThumbBy distance: CGFloat, from startOffset: CGFloat) -> CGFloat {
        guard travel > Self.tolerance else { return min(max(startOffset, 0), overflow) }
        return min(max(startOffset + distance * overflow / travel, 0), overflow)
    }
}
