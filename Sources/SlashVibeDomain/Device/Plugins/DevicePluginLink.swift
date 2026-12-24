import Foundation

/// One authenticated lifetime. A direct WebSocket replacement inherits this link,
/// a reconnect after a real close gets a new one even for an identical plugin ID.
/// The server invalidates it before publishing close, so delayed consumers can
/// reject work without waiting for a separate event stream to catch up.
public final class DevicePluginLink: @unchecked Sendable, Equatable {
    public let pluginID: String
    private let lock = NSLock()
    private var open = true

    public init(_ pluginID: String) { self.pluginID = pluginID }

    public var isOpen: Bool { lock.withLock { open } }
    public func close() { lock.withLock { open = false } }

    public static func == (lhs: DevicePluginLink, rhs: DevicePluginLink) -> Bool {
        lhs === rhs
    }
}

public typealias DevicePluginInbound<Event: Sendable> = (link: DevicePluginLink, event: Event)
