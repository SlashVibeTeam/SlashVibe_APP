import SlashVibeDeviceProtocols
import SlashVibeDomain

extension DevicePluginLinkServer {
    /// The single mapping point from Domain notification → PluginLink wire op (the coordinator only sees Domain shapes).
    static func wireMessage(for notice: DevicePluginDisplayNotice) -> PluginLinkMessage {
        switch notice {
        case .started(let parameters, let fps):
            return .displayStarted(PluginLinkDisplayStarted(
                width: parameters.width,
                height: parameters.height,
                logicalWidth: parameters.logicalWidth,
                logicalHeight: parameters.logicalHeight,
                format: parameters.format,
                maxFrameBytes: parameters.maxFrameBytes,
                fps: fps))
        case .startDenied(let reason):
            return .displayStartDenied(PluginLinkDisplayStartDenied(reason: reason))
        case .stopped(let reason):
            return .displayStopped(PluginLinkDisplayStopped(reason: reason))
        case .frameRejected(let reason):
            return .displayFrameRejected(PluginLinkDisplayFrameRejected(reason: reason))
        }
    }

    /// The single mapping point from Domain microphone notification → PluginLink wire op, same as above. The reason is taken directly from Domain's
    /// closed set (plugin-link-v1 "Termination reason catalog").
    static func wireMessage(for notice: DeviceMicNotice) -> PluginLinkMessage {
        switch notice {
        case .subscribed(let format, let origin):
            return .micSubscribed(PluginLinkMicSubscribed(format: format, source: origin))
        case .denied(let reason):
            return .micSubscribeDenied(PluginLinkMicSubscribeDenied(reason: reason))
        case .stopped(let reason):
            return .micStopped(PluginLinkMicStopped(reason: reason))
        }
    }

    /// The single mapping point from Domain input event → wire fact fields (one of two), same as above.
    static func wirePayload(for event: DevicePluginJoystickEvent) -> PluginLinkJoystickState {
        let direction: DevicePluginJoystickEvent.Direction?
        let reset: Bool?
        switch event.fact {
        case .direction(let value):
            direction = value
            reset = nil
        case .reset:
            direction = nil
            reset = true
        }
        return PluginLinkJoystickState(
            direction: direction,
            reset: reset,
            sequence: Int(event.sequence),
            eventTimeMs: Int(event.eventTimeMilliseconds),
            generation: Int(event.generation))
    }
}
