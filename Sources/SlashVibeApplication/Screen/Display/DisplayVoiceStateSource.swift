import SlashVibeDomain
import SlashVibeDeviceProtocols

/// A slow display may skip intermediate pictures. The revision preserves a forced
/// refresh even if the voice phase has already returned to the previous value.
/// Recording commands and terminal results never travel on this stream.
public struct DisplayVoiceUpdate: Sendable, Equatable {
    public let activity: DisplayVoiceActivity
    public let revision: UInt64

    public init(activity: DisplayVoiceActivity, revision: UInt64) {
        self.activity = activity
        self.revision = revision
    }
}

public protocol DisplayVoiceStateSource: AnyObject, Sendable {
    var voiceActivity: DisplayVoiceActivity { get }
    var displayAudioLevels: [AudioLevelSample] { get }
    func makeVoiceActivityStream() -> AsyncStream<DisplayVoiceUpdate>
}
