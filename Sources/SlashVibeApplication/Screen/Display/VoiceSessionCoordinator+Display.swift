import SlashVibeDomain
import SlashVibeDeviceProtocols

extension VoiceSessionCoordinator: DisplayVoiceStateSource {
    public nonisolated var voiceActivity: DisplayVoiceActivity {
        control.displayUpdates.retainedValue?.activity ?? .idle
    }

    public nonisolated var displayAudioLevels: [AudioLevelSample] {
        control.displayLevels.retainedValue ?? []
    }

    public nonisolated func makeVoiceActivityStream() -> AsyncStream<DisplayVoiceUpdate> {
        control.displayUpdates.subscribe(.bufferingNewest(1))
    }
}

extension DisplayVoiceActivity {
    init(_ state: VoiceSessionState) {
        self = switch state {
        case .idle: .idle
        case .preparing: .preparing
        case .connecting: .connecting
        case .recording: .recording
        case .finalizing: .finalizing
        case .failed: .failed
        }
    }
}
