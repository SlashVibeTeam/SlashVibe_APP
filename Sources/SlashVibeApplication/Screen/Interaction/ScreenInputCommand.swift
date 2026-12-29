import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// A gesture can outlive its recipient. Every effect, including timer decisions,
/// carries the authorization and destination of the physical down edge.
struct ScreenInputCommand: Sendable {
    enum Voice: Sendable, Equatable {
        case idle(after: UUID?)
        case pending(ScreenVoiceInputCoordinator.Press)
        case recording(UUID)
    }

    struct Target: Sendable, Equatable {
        let grantID: UUID
        let voice: Voice
        let process: pid_t?
    }

    enum Action: Sendable, Equatable {
        case speak(ScreenInputEvent, mode: PushToTalkMode? = nil)
        case release(down: ScreenInputEvent, up: ScreenInputEvent?)
        case confirm(ScreenInputEvent)
        case cancel(ScreenInputEvent)
        case chord(Bool)
        case undo
        case perform(KeymapAction)
    }

    let target: Target
    let action: Action
}
