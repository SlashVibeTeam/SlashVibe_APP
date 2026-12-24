import Foundation
import SlashVibeApplication
import SlashVibeDomain
import Testing

// Plugin-ingress behavior surface of the microphone: for the contract see "Audio channel" in docs/modules/Plugins/plugin-link-v1.md
// and ADR 0008 decision 4.

actor MicListenerProbe {
    private(set) var listeners: [DeviceMicListener] = []

    func collect(_ stream: AsyncStream<DeviceMicAccessSnapshot>) {
        Task {
            for await snapshot in stream {
                await self.apply(snapshot)
            }
        }
    }

    private func apply(_ snapshot: DeviceMicAccessSnapshot) {
        listeners = snapshot.listeners
    }
}

/// Three admission facts on the host side.
struct MicAdmission: Sendable {
    var deviceMicrophone = true
    var systemInput = true
    var permission = true
}

@Suite
struct DeviceMicPluginIngressTests {
    private actor AvailabilityCheck {
        private var continuation: CheckedContinuation<Bool, Never>?
        var pending: Bool { continuation != nil }

        func check() async -> Bool {
            await withCheckedContinuation { continuation = $0 }
        }

        func allow() {
            continuation?.resume(returning: true)
            continuation = nil
        }
    }

    private struct Environment {
        let ingress: DeviceMicPluginIngress
        let linkServer: StubLinkServer
        let micAccess: DeviceMicAccessCoordinator
        let listeners: MicListenerProbe
    }

    private func makeEnvironment(_ admission: MicAdmission = MicAdmission()) async -> Environment {
        let linkServer = StubLinkServer()
        let micAccess = DeviceMicAccessCoordinator()
        let listeners = MicListenerProbe()
        await listeners.collect(await micAccess.makeSnapshotStream())
        let ingress = DeviceMicPluginIngress(
            linkServer: linkServer,
            micAccess: micAccess,
            isDeviceMicrophoneAvailable: { admission.deviceMicrophone },
            isSystemInputAvailable: { admission.systemInput },
            isMicrophonePermissionGranted: { admission.permission })
        await ingress.start()
        return Environment(
            ingress: ingress, linkServer: linkServer, micAccess: micAccess, listeners: listeners)
    }

    @Test
    func subscriptionIsAdmittedAndAcknowledgedWithItsOrigin() async throws {
        let environment = await makeEnvironment()

        await environment.linkServer.emitMicCommand(
            .subscribeRequested(pluginID: "a.alpha", origin: .systemMic))

        await eventuallyHolds("the plugin receives the subscribed acknowledgement for systemMic") {
            await environment.linkServer.micNotices(to: "a.alpha")
                == [.subscribed(format: .linear16Mono16k, origin: .systemMic)]
        }
        await eventuallyHolds("the listener roster includes the subscribed plugin") {
            await environment.listeners.listeners
                == [DeviceMicListener(pluginID: "a.alpha", origin: .systemMic)]
        }
    }

    @Test(arguments: [
        (MicAdmission(deviceMicrophone: false), DeviceMicOrigin.deviceMic, DeviceMicReason.deviceUnavailable),
        (MicAdmission(systemInput: false), DeviceMicOrigin.systemMic, DeviceMicReason.inputUnavailable),
        (MicAdmission(permission: false), DeviceMicOrigin.systemMic, DeviceMicReason.permissionDenied),
        (MicAdmission(permission: false), DeviceMicOrigin.deviceMic, DeviceMicReason.permissionDenied),
    ])
    func unavailableOrUnauthorizedOriginIsDenied(
        admission: MicAdmission, origin: DeviceMicOrigin, reason: DeviceMicReason
    ) async throws {
        let environment = await makeEnvironment(admission)

        await environment.linkServer.emitMicCommand(
            .subscribeRequested(pluginID: "a.alpha", origin: origin))

        // Business rejection rather than disconnect: the plugin can retry.
        await eventuallyHolds { await environment.linkServer.micNotices(to: "a.alpha") == [.denied(reason)] }
        #expect(await environment.listeners.listeners.isEmpty)
    }

    @Test
    func unsubscribeRemovesListenerWithoutNotice() async throws {
        let environment = await makeEnvironment()
        await environment.linkServer.emitMicCommand(
            .subscribeRequested(pluginID: "a.alpha", origin: .deviceMic))
        try #require(await eventuallyHolds("the plugin is registered as a deviceMic listener") {
            await environment.listeners.listeners == [DeviceMicListener(pluginID: "a.alpha", origin: .deviceMic)]
        })

        await environment.linkServer.emitMicCommand(.unsubscribeRequested(pluginID: "a.alpha"))

        await eventuallyHolds { await environment.listeners.listeners.isEmpty }
        // A voluntary unsubscribe produces no termination notice.
        #expect(await environment.linkServer.micNotices(to: "a.alpha")
            == [.subscribed(format: .linear16Mono16k, origin: .deviceMic)])
    }

    /// Device unavailability terminates only the `deviceMic` subscription and notifies the plugin; the `systemMic` subscription is kept.
    @Test
    func deviceUnavailableTerminatesOnlyDeviceMicrophoneSubscriptions() async throws {
        let environment = await makeEnvironment()
        await environment.linkServer.emitMicCommand(
            .subscribeRequested(pluginID: "a.alpha", origin: .deviceMic))
        await environment.linkServer.emitMicCommand(
            .subscribeRequested(pluginID: "b.beta", origin: .systemMic))
        try #require(await eventuallyHolds("both plugins are registered as listeners") {
            await environment.listeners.listeners == [
                DeviceMicListener(pluginID: "a.alpha", origin: .deviceMic),
                DeviceMicListener(pluginID: "b.beta", origin: .systemMic),
            ]
        })

        await environment.ingress.handleDeviceUnavailable()

        await eventuallyHolds("the deviceMic subscriber receives the stopped notice") {
            await environment.linkServer.micNotices(to: "a.alpha")
                == [.subscribed(format: .linear16Mono16k, origin: .deviceMic), .stopped(.deviceUnavailable)]
        }
        #expect(await environment.linkServer.micNotices(to: "b.beta")
            == [.subscribed(format: .linear16Mono16k, origin: .systemMic)])
        await eventuallyHolds("the listener roster keeps only the systemMic subscriber") {
            await environment.listeners.listeners
                == [DeviceMicListener(pluginID: "b.beta", origin: .systemMic)]
        }
        #expect(await environment.listeners.listeners
            == [DeviceMicListener(pluginID: "b.beta", origin: .systemMic)])
    }

    @Test
    func connectionClosedRemovesTheListener() async throws {
        let environment = await makeEnvironment()
        await environment.linkServer.emitMicCommand(
            .subscribeRequested(pluginID: "a.alpha", origin: .deviceMic))
        try #require(await eventuallyHolds("the plugin is registered as a deviceMic listener") {
            await environment.listeners.listeners == [DeviceMicListener(pluginID: "a.alpha", origin: .deviceMic)]
        })

        await environment.linkServer.emit(.closed(pluginID: "a.alpha"))

        // The subscriber process has exited: remove silently, with no termination notice.
        await eventuallyHolds { await environment.listeners.listeners.isEmpty }
        #expect(await environment.linkServer.micNotices(to: "a.alpha")
            == [.subscribed(format: .linear16Mono16k, origin: .deviceMic)])
    }

    @Test(.bug(id: "mic-reopened-by-disconnected-subscriber", "A late microphone check must not grant audio to the next connection"))
    func disconnectedSubscriberCannotAcquireTheMicrophoneAfterReconnect() async throws {
        let check = AvailabilityCheck()
        let server = StubLinkServer()
        let access = DeviceMicAccessCoordinator()
        let ingress = DeviceMicPluginIngress(
            linkServer: server, micAccess: access,
            isDeviceMicrophoneAvailable: { await check.check() },
            isSystemInputAvailable: { true }, isMicrophonePermissionGranted: { true })
        await ingress.start()
        await server.emitMicCommand(.subscribeRequested(pluginID: "a.alpha", origin: .deviceMic))
        try #require(await eventuallyHolds { await check.pending })
        await server.emit(.closed(pluginID: "a.alpha"))
        await server.emit(.connected(pluginID: "a.alpha"))
        await check.allow()
        await server.emitMicCommand(.subscribeRequested(pluginID: "b.beta", origin: .systemMic))
        try #require(await eventuallyHolds { await !server.micNotices(to: "b.beta").isEmpty })
        var roster = await access.makeSnapshotStream().makeAsyncIterator()
        let snapshot = await roster.next()
        #expect(snapshot?.listeners == [DeviceMicListener(pluginID: "b.beta", origin: .systemMic)])
        #expect(await server.micNotices(to: "a.alpha").isEmpty)
        await ingress.stop()
    }

    @Test(.bug(id: "mic-listeners-after-ingress-stop", "Host shutdown must remove subscriptions even when the close listener has stopped"))
    func stoppingIngressRevokesEveryMicrophoneSubscription() async throws {
        let environment = await makeEnvironment()
        await environment.linkServer.emitMicCommand(.subscribeRequested(pluginID: "a.alpha", origin: .systemMic))
        await environment.linkServer.emitMicCommand(.subscribeRequested(pluginID: "b.beta", origin: .deviceMic))
        try #require(await eventuallyHolds { await environment.listeners.listeners.count == 2 })
        await environment.ingress.stop()
        await eventuallyHolds { await environment.listeners.listeners.isEmpty }
    }
}
