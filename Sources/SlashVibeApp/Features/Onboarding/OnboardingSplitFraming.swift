import Foundation
import CoreGraphics

/// Presentation-only framing, applied directly to the movie layer. Keeping the
/// playback clock out of SwiftUI avoids rebuilding the tutorial at video rate.
struct OnboardingSplitFraming: Equatable {
    /// Frame 50 is the first settled controller frame; the remaining 0.68s is a static tail.
    /// Handing over earlier swaps a moving controller for the settled endpoint, a visible jump.
    static let teachingRevealTime: TimeInterval = 50.0 / 25

    let origin: CGRect
    let target: CGRect
    let viewport: CGSize

    func frame(at seconds: TimeInterval, in bounds: CGRect) -> CGRect {
        let progress = OnboardingPosturesLayout.splitExpansionProgress(at: seconds)
        let width = origin.width + (target.width - origin.width) * progress
        let height = origin.height + (target.height - origin.height) * progress
        let center = CGPoint(x: origin.midX + (target.midX - origin.midX) * progress,
                             y: origin.midY + (target.midY - origin.midY) * progress)
        return CGRect(x: bounds.minX + (center.x - width / 2) / viewport.width * bounds.width,
                      y: bounds.minY + (center.y - height / 2) / viewport.height * bounds.height,
                      width: width / viewport.width * bounds.width,
                      height: height / viewport.height * bounds.height)
    }
}
