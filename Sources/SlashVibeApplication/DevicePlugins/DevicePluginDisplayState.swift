import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// External projection of the display service: the device's current display channel, the holders of the two display slots, the name screen, and the user-selected
/// display source with the candidates in the KEY4 cycle. On a real device the channel changes as the device slot's display session opens and ends; the inspection surface
/// holder can exist while the device slot is empty.
public struct DevicePluginDisplayState: Sendable, Equatable {
    public var channel: DisplayChannel?
    /// Device slot holder (the plugin shown on the device endpoint's screen); nil when there is no live session. The name screen does not count as a holder.
    public var holder: String?
    /// Inspection surface holder (the plugin previewed inside the host); nil when there is no live session.
    public var logicalHolder: String?
    /// The plugin whose name screen is currently shown on the Screen slot; nil when none.
    public var nameCard: String?
    /// The source shown on the device screen. When the endpoint's display surface reports a channel, this is the device-confirmed value, nil if unreadable; when it does not report a channel,
    /// it is the source the host decided to show (the host draws that screen itself); nil when there is no ready device endpoint.
    public var shown: DisplayOrigin?
    /// The user-selected display source; `.automatic` if KEY4 has never been pressed (first come, first served).
    public var selection: DisplaySourceSelection
    /// Plugins in the KEY4 cycle, sorted by display name.
    public var candidates: [DisplayCandidate]
    /// Mac display state; nil = unknown.
    public var hostDisplayAsleep: Bool?

    public init(
        channel: DisplayChannel? = nil,
        holder: String? = nil,
        logicalHolder: String? = nil,
        nameCard: String? = nil,
        shown: DisplayOrigin? = nil,
        selection: DisplaySourceSelection = .automatic,
        candidates: [DisplayCandidate] = [],
        hostDisplayAsleep: Bool? = nil
    ) {
        self.channel = channel
        self.holder = holder
        self.logicalHolder = logicalHolder
        self.nameCard = nameCard
        self.shown = shown
        self.selection = selection
        self.candidates = candidates
        self.hostDisplayAsleep = hostDisplayAsleep
    }
}
