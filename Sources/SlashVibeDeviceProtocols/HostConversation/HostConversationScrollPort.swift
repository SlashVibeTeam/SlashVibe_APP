import Foundation
import SlashVibeDomain

public enum HostConversationScrollError: Error, Sendable, Equatable {
    case unsupportedHost
    case permissionMissing
    case targetUnavailable
    case targetChanged
    case eventCreationFailed
}

/// Window observation and event posting share the gesture's synchronous cancellation boundary.
/// Target discovery and validation can wait for another process.
@MainActor
public protocol HostConversationScrollPort: AnyObject, Sendable {
    func prepare(for anchor: JumpAnchor) async throws(HostConversationScrollError)
    /// Check the gesture immediately before posting. Positive values scroll toward newer content.
    func scroll(pixels: Int, stillCurrent: @MainActor () -> Bool) async throws(HostConversationScrollError)
    func clearTarget()
    /// Release cached calibration when the handoff/session ends.
    func resetTarget()
}

public extension HostConversationScrollPort {
    func resetTarget() { clearTarget() }
}
