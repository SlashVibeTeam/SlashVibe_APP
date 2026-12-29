import SlashVibeDeviceProtocols

/// The most recent projection may still be in flight. Only an applied receipt
/// on this connection can authorize actions against a task.
public struct ScreenSnapshot: Sendable, Equatable {
    public internal(set) var connectionState: ScreenConnectionState = .disconnected
    public internal(set) var displayState = DisplayState()
    public internal(set) var navigationState: DisplayNavigationState?
    public internal(set) var lastAppliedSequence: UInt64?

    public var tutorialInputAvailable: Bool {
        connectionState.phase == .ready && connectionState.deviceInfo?.supportsInputReturn == true
    }
}
