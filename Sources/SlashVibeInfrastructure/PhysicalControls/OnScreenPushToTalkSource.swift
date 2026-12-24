import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

public final class OnScreenPushToTalkSource: PhysicalControlEventSource {
    public let events: AsyncStream<PhysicalControlEvent>
    private let continuation: AsyncStream<PhysicalControlEvent>.Continuation

    public init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    deinit { continuation.finish() }

    public func sendPressed() {
        continuation.yield(
            PhysicalControlEvent(source: .onScreenButton, kind: .pushToTalkPressed)
        )
    }

    public func sendReleased() {
        continuation.yield(
            PhysicalControlEvent(source: .onScreenButton, kind: .pushToTalkReleased)
        )
    }
}
