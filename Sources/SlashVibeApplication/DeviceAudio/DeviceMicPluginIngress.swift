import Foundation
import SlashVibeDomain

/// Plugin ingress for the microphone: translates subscription control on a connection into admission calls, and translates admission terminations back into
/// connection notifications (plugin-link-v1 "audio channel", ADR 0008 decision 4). The subscription source of truth is in
/// `DeviceMicAccessCoordinator` — this type only translates: when authorization is missing or the source is unavailable it replies with a business rejection
/// (the connection stays, and the plugin can retry), voluntary unsubscription is removed silently; when a connection closes, that plugin's listener is removed,
/// without depending on process events.
public actor DeviceMicPluginIngress {
    private let linkServer: any DevicePluginLinkServerPort
    private let micAccess: DeviceMicAccessCoordinator
    /// Whether the device microphone is available (injected via closure): the real device's UAC microphone is in the loop, or the simulated device is the current endpoint and an input device is selected.
    private let isDeviceMicrophoneAvailable: @Sendable () async -> Bool
    /// Whether the Mac has a default input device (injected via closure).
    private let isSystemInputAvailable: @Sendable () -> Bool
    /// Whether the host holds microphone authorization (injected via closure); both sources require authorization.
    private let isMicrophonePermissionGranted: @Sendable () -> Bool
    private let logHandler: @Sendable (String, LogLevel) -> Void

    private var tasks: [Task<Void, Never>] = []
    private var started = false
    private var stopped = false

    public init(
        linkServer: any DevicePluginLinkServerPort,
        micAccess: DeviceMicAccessCoordinator,
        isDeviceMicrophoneAvailable: @escaping @Sendable () async -> Bool,
        isSystemInputAvailable: @escaping @Sendable () -> Bool,
        isMicrophonePermissionGranted: @escaping @Sendable () -> Bool,
        logHandler: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) {
        self.linkServer = linkServer
        self.micAccess = micAccess
        self.isDeviceMicrophoneAvailable = isDeviceMicrophoneAvailable
        self.isSystemInputAvailable = isSystemInputAvailable
        self.isMicrophonePermissionGranted = isMicrophonePermissionGranted
        self.logHandler = logHandler
    }

    /// Start consuming subscription control and connection events (once at host startup).
    public func start() async {
        guard !started, !stopped else { return }
        started = true
        let connections = await linkServer.makeConnectionEventsStream()
        let terminations = await micAccess.makeTerminationStream()
        guard !stopped else { return }
        let server = linkServer
        tasks.append(Task { [weak self] in
            for await request in server.micEvents {
                await self?.handleMicCommand(request)
            }
        })
        tasks.append(Task {
            for await termination in terminations {
                await server.sendMicNotice(.stopped(termination.reason), to: termination.link)
            }
        })
        // A newer connection event may displace a close in the bounded stream.
        // Check the links themselves so a delayed close cannot revoke a successor.
        tasks.append(Task { [micAccess] in
            for await _ in connections {
                await micAccess.removeClosedLinks()
            }
        })
    }

    public func stop() async {
        stopped = true
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        await micAccess.stop()
    }

    /// Device unavailable: cancel plugins' subscriptions to the device microphone, and notify each plugin via the termination path.
    public func handleDeviceUnavailable() async {
        await micAccess.endAll(origin: .deviceMic, reason: .deviceUnavailable)
    }

    private func handleMicCommand(_ request: DevicePluginInbound<DeviceMicCommandEvent>) async {
        let link = request.link
        guard !stopped, link.isOpen else { return }
        switch request.event {
        case .subscribeRequested(_, let origin):
            let requestedAt = ContinuousClock.now
            let denial = await denialReason(for: origin)
            guard !stopped, link.isOpen else { return }
            if let reason = denial {
                logHandler("plugin.mic denied id=\(link.pluginID) origin=\(origin.rawValue) reason=\(reason.rawValue)", .warning)
                await linkServer.sendMicNotice(.denied(reason), to: link)
                return
            }
            let accepted = await micAccess.subscribe(link, origin: origin, requestedAt: requestedAt)
            guard !stopped, link.isOpen else { return }
            let notice: DeviceMicNotice = accepted
                ? .subscribed(format: .linear16Mono16k, origin: origin)
                : .denied(origin.unavailableReason)
            await linkServer.sendMicNotice(notice, to: link)
        case .unsubscribeRequested:
            await micAccess.unsubscribe(link)
        }
    }

    /// Authorization first, then source availability.
    private func denialReason(for origin: DeviceMicOrigin) async -> DeviceMicReason? {
        guard isMicrophonePermissionGranted() else { return .permissionDenied }
        let isAvailable: Bool
        switch origin {
        case .deviceMic: isAvailable = await isDeviceMicrophoneAvailable()
        case .systemMic: isAvailable = isSystemInputAvailable()
        }
        return isAvailable ? nil : origin.unavailableReason
    }
}
