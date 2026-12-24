import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Read-only copy of every frame handed to the device link (for in-host preview): both pixel frames and component-tree render results pass through the same validation point.
public struct DevicePluginPreviewFrame: Sendable, Equatable {
    public let pluginID: String
    public let jpeg: Data
    public let parameters: DevicePluginDisplayParameters

    public init(pluginID: String, jpeg: Data, parameters: DevicePluginDisplayParameters) {
        self.pluginID = pluginID
        self.jpeg = jpeg
        self.parameters = parameters
    }
}
