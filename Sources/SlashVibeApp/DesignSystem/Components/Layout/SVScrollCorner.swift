import SwiftUI

/// The rounded container an `SVScrollView` sits in. The scroll thumb runs at the container corner's radius from the
/// container's trailing edge, so that at either end of its travel its cap is concentric with the corner.
enum SVScrollCorner: Equatable {
    /// A page that reaches the window's trailing edge.
    case window
    /// The fixed-height middle of an `SVDialog`, inset from the card edge by the card padding.
    case dialog
    /// Any other rounded box: its corner radius, and how far its trailing edge lies beyond the scroll view's.
    case container(radius: CGFloat, trailingOutset: CGFloat = 0)

    /// The container's corner radius: the thumb's centerline lies this far inside the container's trailing edge.
    var radius: CGFloat {
        switch self {
        case .window: Theme.Radius.window
        case .dialog: Theme.Radius.dialog
        case .container(let radius, _): radius
        }
    }

    /// Distance from the scroll view's trailing edge out to the container's trailing edge.
    var trailingOutset: CGFloat {
        switch self {
        case .window: 0
        case .dialog: SVDialogLayout.padding
        case .container(_, let outset): outset
        }
    }

    /// Room content at the scroll view's trailing edge leaves so the widest thumb does not crowd it: from the scroll
    /// view's trailing edge to the thumb's leading side at its widest, plus `Theme.Spacing.sm`.
    var thumbClearance: CGFloat {
        max(0, radius - trailingOutset + SVScrollThumbGeometry.activeWidth / 2) + Theme.Spacing.sm
    }
}
