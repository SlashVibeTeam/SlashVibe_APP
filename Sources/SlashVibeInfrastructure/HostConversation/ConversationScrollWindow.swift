import AppKit
import SlashVibeDeviceProtocols

/// Focus checks and event posting must be synchronous with gesture cancellation.
/// Window notifications can outlive a gesture and must return to the same executor.
@MainActor
struct ConversationScrollWindow {
    let foregroundPID: () throws -> pid_t
    let isForeground: (pid_t) -> Bool
    let send: (Int, CGPoint) throws -> Void
    let observe: @MainActor (
        ConversationScrollTarget, @escaping @MainActor (ConversationScrollWindowChange) -> Void
    ) async throws -> any ConversationScrollWindowSubscription

    static func live(bundleID: String) -> Self {
        Self(
            foregroundPID: { try currentPID(bundleID: bundleID) },
            isForeground: { NSWorkspace.shared.frontmostApplication?.processIdentifier == $0 },
            send: post,
            observe: { try await ConversationScrollWindowObserver(target: $0, onChange: $1) }
        )
    }

    private static func currentPID(bundleID: String) throws -> pid_t {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == bundleID else {
            throw HostConversationScrollError.targetUnavailable
        }
        return app.processIdentifier
    }

    private static func post(pixels: Int, at point: CGPoint) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: Int32(clamping: -pixels), wheel2: 0, wheel3: 0) else {
            throw HostConversationScrollError.eventCreationFailed
        }
        event.location = point
        event.flags = []
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.post(tap: .cgSessionEventTap)
    }
}
