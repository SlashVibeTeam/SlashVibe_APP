import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import Testing

// Behavior surface of the on-screen display service: for the contract see docs/modules/Plugins/plugin-link-v1.md
// "Activation and lifecycle", "Pixel frame channel", "Input event channel", "Speaker channel".

actor DisplayStateCollector {
    private(set) var states: [DevicePluginDisplayState] = []

    func collect(_ stream: AsyncStream<DevicePluginDisplayState>) {
        Task {
            for await state in stream {
                await self.append(state)
            }
        }
    }

    private func append(_ state: DevicePluginDisplayState) {
        states.append(state)
    }

    func latest() -> DevicePluginDisplayState? {
        states.last
    }
}

actor PreviewFrameCollector {
    private(set) var frames: [DevicePluginPreviewFrame] = []

    func collect(_ stream: AsyncStream<DevicePluginPreviewFrame>) {
        Task {
            for await frame in stream {
                await self.append(frame)
            }
        }
    }

    private func append(_ frame: DevicePluginPreviewFrame) {
        frames.append(frame)
    }
}

/// Component-tree rendering stand-in: whatever tree it receives, it returns fixed bytes.
private struct StubViewRenderer: DevicePluginViewRenderer {
    let jpeg: Data

    func renderFrame(
        _ view: DevicePluginView,
        packageRoot: URL,
        parameters: DevicePluginDisplayParameters
    ) async -> Data? {
        jpeg
    }
}

private actor SuspendedCardRenderer: DevicePluginViewRenderer {
    private var completion: CheckedContinuation<Data?, Never>?
    var isRendering: Bool { completion != nil }

    func renderFrame(
        _ view: DevicePluginView, packageRoot: URL, parameters: DevicePluginDisplayParameters
    ) async -> Data? {
        await withCheckedContinuation { completion = $0 }
    }

    func finish() {
        completion?.resume(returning: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        completion = nil
    }
}

private func waitUntil(
    timeout: TimeInterval = 5,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    await eventuallyHolds(timeout: .seconds(timeout), sourceLocation: sourceLocation, condition)
}

/// Two rows of the logical-surface admission matrix: preview focus, non-preview.
enum LogicalAdmissionRow: String, CaseIterable {
    case previewed
    case notPreviewed
}

/// The two entries of a timing violation (plugin-link-v1 "Activation and lifecycle"): sending frames while inactive, fps outside the closed set.
enum ProtocolViolation: String, CaseIterable, Sendable {
    case frameWithoutActiveSession
    case fpsOutsideClosedSet
}

/// The plugin messages that presuppose a display session (plugin-link-v1 "Activation and lifecycle").
enum SessionMessage: String, CaseIterable, Sendable {
    case frame
    case componentTree
    case displayStop
}

/// True once the coordinator has judged the plugin's late message, as dropped or as a violation. The frame and view
/// streams keep only the newest element, so the next message on them may be sent only after this.
private func hasJudgedLateMessage(of pluginID: String, in logs: LogCapture) -> Bool {
    logs.messages().contains {
        $0.contains("dropped id=\(pluginID) ") || $0.contains("violation id=\(pluginID) ")
    }
}

@Suite
struct DevicePluginDisplayCoordinatorTests {
    private func makeEnvironment(
        configuration: DevicePluginDisplayCoordinator.Configuration = DevicePluginDisplayCoordinator.Configuration(),
        logicalDisplaySink: StubDisplaySink? = nil,
        viewRenderer: (any DevicePluginViewRenderer)? = nil,
        packageRoot: @escaping @Sendable (String) async -> URL? = { _ in nil },
        nap: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        logHandler: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) -> (
        display: DevicePluginDisplayCoordinator,
        linkServer: StubLinkServer,
        displaySink: StubDisplaySink
    ) {
        let linkServer = StubLinkServer()
        let displaySink = StubDisplaySink()
        let display = DevicePluginDisplayCoordinator(
            linkServer: linkServer,
            displaySink: displaySink,
            speakerSink: StubSpeakerSink(),
            logicalDisplaySink: logicalDisplaySink,
            viewRenderer: viewRenderer,
            packageRoot: packageRoot,
            configuration: configuration,
            logHandler: logHandler,
            nap: nap)
        return (display, linkServer, displaySink)
    }

    private func emit(
        _ message: SessionMessage, from pluginID: String, on linkServer: StubLinkServer
    ) async {
        switch message {
        case .frame:
            await linkServer.emitFrame(DevicePluginFrameEvent(
                pluginID: pluginID, jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        case .componentTree:
            await linkServer.emitView(DevicePluginViewEvent(
                pluginID: pluginID, view: .text("hello", style: .body, tone: .normal)))
        case .displayStop:
            await linkServer.emitControl(.displayStopRequested(pluginID: pluginID))
        }
    }

    /// Moves the preview to the plugin and waits for its session to start.
    private func startPreviewSession(
        _ pluginID: String,
        on display: DevicePluginDisplayCoordinator,
        linkServer: StubLinkServer
    ) async throws {
        await display.setPreviewedPlugin(pluginID)
        await linkServer.emitControl(.displayStartRequested(pluginID: pluginID, fps: nil))
        try await waitUntil {
            await linkServer.notices(to: pluginID).contains(.started(parameters: .current, fps: 30))
        }
    }

    /// Environment with a speaker stand-in: speaker-channel cases take the speaker output from here.
    private func makeSpeakerEnvironment(
        logicalDisplaySink: StubDisplaySink? = nil
    ) -> (
        display: DevicePluginDisplayCoordinator,
        linkServer: StubLinkServer,
        displaySink: StubDisplaySink,
        speakerSink: StubSpeakerSink
    ) {
        let linkServer = StubLinkServer()
        let displaySink = StubDisplaySink()
        let speakerSink = StubSpeakerSink()
        let display = DevicePluginDisplayCoordinator(
            linkServer: linkServer,
            displaySink: displaySink,
            speakerSink: speakerSink,
            logicalDisplaySink: logicalDisplaySink)
        return (display, linkServer, displaySink, speakerSink)
    }

    // MARK: - Display surfaces

    @Test
    func unexpectedMonitorChannelReleasesTheDeviceSession() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        let states = DisplayStateCollector()
        await states.collect(await display.makeStateStream())
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))

        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }

        // The device cannot unilaterally leave streaming: when it really sees monitor it reclaims uniformly by dependency invalidation,
        // and the holder, the device session and the plugin terminal state switch together.
        await display.handleDisplayChannel(.monitor)
        try await waitUntil { await states.latest()?.holder == nil }
        #expect(await states.latest()?.channel == .monitor)
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable)))
        #expect(await displaySink.deactivateCount == 1)
    }

    @Test
    func displayStartDeniedWhenDeviceUnavailable() async throws {
        let (display, linkServer, _) = makeEnvironment()
        await display.start()

        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))

        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.startDenied(.deviceUnavailable))
        }
    }

    @Test
    func displayStartActivatesHolderAndBusyDeniesOthers() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))

        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 45))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 45))
        }

        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.startDenied(.busy))
        }
        // The holder is unaffected by applications from other plugins.
        #expect(await linkServer.violations.isEmpty)
    }

    @Test
    func planeReleasedWhenFirstActivationHitsDeviceUnavailable() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()

        // The first grant runs into device unavailability: the occupancy returns with the rejection, and another plugin can be granted immediately.
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.startDenied(.deviceUnavailable))
        }
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }
    }

    @Test
    func planeReleasedWhenDeviceBecomesUnavailableDuringSession() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        // Device going offline ends the holder's session and returns the occupancy: another plugin can then be granted.
        await display.handleDeviceUnavailable()
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable))
        }
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }
    }

    // MARK: - Speaker channel (plugin-link-v1"Speaker channel")

    @Test
    func speakerPCMRoutesOnlyToTheDeviceSlotHolder() async throws {
        let (display, linkServer, displaySink, speakerSink) = makeSpeakerEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        // PCM from a non-holder is silently dropped: the connection stays and it is not a protocol violation.
        await linkServer.emitSpeakerPCM(DevicePluginSpeakerPCMEvent(pluginID: "b.beta", pcm: Data([2, 0])))
        await linkServer.emitSpeakerPCM(DevicePluginSpeakerPCMEvent(pluginID: "a.alpha", pcm: Data([1, 0])))
        try await waitUntil { await speakerSink.submitted.count == 1 }

        #expect(await speakerSink.submitted == [Data([1, 0])])
        #expect(await linkServer.violations.isEmpty)
    }

    @Test
    func speakerStopsWithTheDeviceSlotSessionAndFollowsTheNextHolder() async throws {
        let (display, linkServer, displaySink, speakerSink) = makeSpeakerEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await linkServer.emitSpeakerPCM(DevicePluginSpeakerPCMEvent(pluginID: "a.alpha", pcm: Data([1, 0])))
        try await waitUntil { await speakerSink.submitted.count == 1 }

        // The device leaves: the sound stops together with the picture, and PCM after the former holder no longer reaches the output.
        await display.handleDeviceUnavailable()
        try await waitUntil { await speakerSink.stopCount == 1 }
        await linkServer.emitSpeakerPCM(DevicePluginSpeakerPCMEvent(pluginID: "a.alpha", pcm: Data([1, 1])))
        #expect(await speakerSink.submitted == [Data([1, 0])])

        // The new holder's PCM continues to the same output; when it yields the display the output stops once more.
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }
        await linkServer.emitSpeakerPCM(DevicePluginSpeakerPCMEvent(pluginID: "b.beta", pcm: Data([2, 0])))
        try await waitUntil { await speakerSink.submitted.count == 2 }
        await linkServer.emitControl(.displayStopRequested(pluginID: "b.beta"))
        try await waitUntil { await speakerSink.stopCount == 2 }
    }

    @Test
    func inspectedPluginSpeakerPCMIsDroppedWhileAnotherPluginHoldsTheDeviceSlot() async throws {
        // The real device shows a.alpha, and b.beta is on the inspection surface: the inspection surface has no device to play on.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink, speakerSink) = makeSpeakerEnvironment(logicalDisplaySink: logicalSink)
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.setPreviewedPlugin("b.beta")
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }

        await linkServer.emitSpeakerPCM(DevicePluginSpeakerPCMEvent(pluginID: "b.beta", pcm: Data([2, 0])))
        await linkServer.emitSpeakerPCM(DevicePluginSpeakerPCMEvent(pluginID: "a.alpha", pcm: Data([1, 0])))
        try await waitUntil { await speakerSink.submitted.count == 1 }

        #expect(await speakerSink.submitted == [Data([1, 0])])
    }

    // MARK: - Input routing (plugin-link-v1"Input event channel")

    /// A test shortcut for input events sent by the device runtime: for the direction value domain see DevicePluginDisplayInputEvent.Direction.
    private func makeDisplayInput(
        kind: DevicePluginDisplayInputEvent.Kind,
        value: UInt8,
        element: UInt8,
        eventID: UInt32,
        generation: UInt32 = 3
    ) -> DevicePluginDisplayInputEvent {
        DevicePluginDisplayInputEvent(
            kind: kind,
            eventID: eventID,
            sampledMilliseconds: 12_345,
            element: element,
            value: value,
            inputGeneration: generation)
    }

    @Test
    func joystickEventsRouteToDisplaySessionHolderOnly() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 45))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 45))
        }

        // The two kinds of facts map one by one: direction (value 1=up), reset; fields pass through as is.
        await display.deliverDeviceInput(
            makeDisplayInput(kind: .joystickDirection, value: 1, element: 0, eventID: 11))
        await display.deliverDeviceInput(
            makeDisplayInput(kind: .reset, value: 0, element: 0, eventID: 13, generation: 4))

        try await waitUntil { await linkServer.joystickEvents(to: "a.alpha").count == 2 }
        let events = await linkServer.joystickEvents(to: "a.alpha")
        #expect(events.map(\.fact) == [
            .direction(.up),
            .reset,
        ])
        #expect(events[0].sequence == 11)
        #expect(events[0].eventTimeMilliseconds == 12_345)
        #expect(events[0].generation == 3)
        #expect(events[1].generation == 4)
        // Only the holder receives; non-holders get zero deliveries.
        #expect(await linkServer.joystickEvents(to: "b.beta").isEmpty)
    }

    @Test
    func joystickEventsDroppedWithoutActiveSessionOrWhenOutOfScope() async throws {
        let (display, linkServer, _) = makeEnvironment()
        await display.start()

        // No display session: silently dropped, not an error (no violation, no delivery); the same for joystick and keys.
        await display.deliverDeviceInput(
            makeDisplayInput(kind: .joystickDirection, value: 2, element: 0, eventID: 1))
        await display.deliverDeviceInput(
            makeDisplayInput(kind: .key, value: 1, element: 2, eventID: 2))
        // wait-exempt: a quiet period: dropped input produces no delivery or violation for 100 ms.
        for _ in 0..<100 {
            let joysticks = await linkServer.sentJoystickEvents
            let keys = await linkServer.sentKeyEvents
            let violations = await linkServer.violations
            if !joysticks.isEmpty || !keys.isEmpty || !violations.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await linkServer.sentJoystickEvents.isEmpty)
        #expect(await linkServer.sentKeyEvents.isEmpty)
        #expect(await linkServer.violations.isEmpty)
    }

    private func whilePresentationIsBusy(
        _ send: @Sendable () -> Void,
        until delivered: @escaping @Sendable () async -> Bool
    ) async throws {
        let done = DispatchSemaphore(value: 0)
        let witness = Task {
            try await waitUntil(delivered)
            done.signal()
        }
        let received = await MainActor.run {
            send()
            return done.wait(timeout: .now() + 2) == .success
        }
        try await witness.value
        #expect(received)
    }

    @Test
    func key4AdvancesOnlyOnceWhilePresentationIsBusyAndSleepReleasesTheSlot() async throws {
        let (display, server, _, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0), nap: Self.sleepingNap)
        let inbound = AsyncStream.makeStream(of: ScreenInboundObservation.self)
        let power = AsyncStream.makeStream(of: HostDisplayPowerState.self)
        let channels = AsyncStream.makeStream(of: DisplayChannel.self)
        await display.followDevice(input: .init { $0.finish() }, inbound: inbound.stream,
                                   channels: channels.stream, power: power.stream)
        try await whilePresentationIsBusy({
            inbound.continuation.yield(.init(event: .inputStateInvalidated, bindingGeneration: .init(rawValue: 1)))
            inbound.continuation.yield(.init(event: .sourceSwitchRequested(sampledMilliseconds: 22),
                                             bindingGeneration: .init(rawValue: 1)))
        }, until: { await server.displayAvailableSent == ["a.alpha"] })
        await server.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }
        channels.continuation.yield(.plugin)
        try await waitUntil { await states.latest()?.channel == .plugin }
        power.continuation.yield(.asleep)
        try await waitUntil { await server.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable)) }
        power.continuation.yield(.awake)
        try await waitUntil { await server.displayAvailableSent == ["a.alpha", "a.alpha"] }
        await display.stop()
    }

    @Test
    func keyEventsRouteToDisplaySessionHolderAsKeyState() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        let input = AsyncStream.makeStream(of: DevicePluginDisplayInputEvent.self)
        await display.followDevice(input: input.stream, inbound: .init { $0.finish() },
                                   channels: .init { $0.finish() }, power: .init { $0.finish() })
        let down = makeDisplayInput(kind: .key, value: 1, element: 2, eventID: 21)
        let up = makeDisplayInput(kind: .key, value: 0, element: 2, eventID: 22)
        try await whilePresentationIsBusy({
            input.continuation.yield(down)
            input.continuation.yield(up)
        }, until: { await linkServer.keyEvents(to: "a.alpha").count == 2 })
        await display.stop()
        let events = await linkServer.keyEvents(to: "a.alpha")
        #expect(events.map(\.key) == [.key2, .key2])
        #expect(events.map(\.pressed) == [true, false])
        #expect(events[0].sequence == 21)
        #expect(events[0].eventTimeMilliseconds == 12_345)
        #expect(events[0].generation == 3)
        // Keys do not mix into the joystick channel; non-holders get zero deliveries.
        #expect(await linkServer.joystickEvents(to: "a.alpha").isEmpty)
        #expect(await linkServer.keyEvents(to: "b.beta").isEmpty)
    }

    @Test
    func joystickEventsStopRoutingAfterSessionEnds() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.deliverDeviceInput(
            makeDisplayInput(kind: .joystickDirection, value: 3, element: 0, eventID: 1))
        try await waitUntil { await linkServer.joystickEvents(to: "a.alpha").count == 1 }

        // After the holder yields, routing stops.
        await linkServer.emitControl(.displayStopRequested(pluginID: "a.alpha"))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.pluginRequested))
        }
        await display.deliverDeviceInput(
            makeDisplayInput(kind: .joystickDirection, value: 3, element: 0, eventID: 2))
        // wait-exempt: a quiet period: no second joystick event arrives after session end for 100 ms.
        for _ in 0..<100 {
            if await linkServer.joystickEvents(to: "a.alpha").count != 1 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await linkServer.joystickEvents(to: "a.alpha").count == 1)
    }

    /// Both violation entries disconnect as invalidMessage, without sending any business notification.
    @Test(arguments: ProtocolViolation.allCases)
    func protocolViolationsAreReported(kind: ProtocolViolation) async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))

        switch kind {
        case .frameWithoutActiveSession:
            await linkServer.emitFrame(DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: Data([0xFF, 0xD9])))
        case .fpsOutsideClosedSet:
            await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 24))
        }

        try await waitUntil { await !linkServer.violations.isEmpty }
        #expect(await linkServer.sentNotices.isEmpty)
    }

    @Test
    func validFrameReachesSink() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        let previews = PreviewFrameCollector()
        await previews.collect(display.previewFrames)
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil { await !linkServer.sentNotices.isEmpty }

        let jpeg = DevicePluginDisplayFrameFixture.baselineJPEG()
        await linkServer.emitFrame(DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: jpeg))

        try await waitUntil { await displaySink.submitted.count == 1 }
        #expect(await displaySink.submitted.first?.pluginID == "a.alpha")
        #expect(await displaySink.submitted.first?.jpeg == jpeg)
        // The preview stream gets a read-only copy of the same frame.
        try await waitUntil { await previews.frames.count == 1 }
        #expect(await previews.frames.first?.pluginID == "a.alpha")
        #expect(await previews.frames.first?.jpeg == jpeg)
    }

    @Test
    func lateFrameAfterHostEndedSessionIsDroppedWithoutDisconnect() async throws {
        // The device is lost and another plugin takes the screen before the former holder's frame arrives.
        let logs = LogCapture()
        let (display, linkServer, displaySink) = makeEnvironment(logHandler: logs.handler)
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.handleDeviceUnavailable()
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }

        await emit(.frame, from: "a.alpha", on: linkServer)
        try await waitUntil { hasJudgedLateMessage(of: "a.alpha", in: logs) }
        await emit(.frame, from: "b.beta", on: linkServer)
        try await waitUntil { await displaySink.submitted.count == 1 }

        #expect(await displaySink.submitted.map(\.pluginID) == ["b.beta"])
        #expect(await linkServer.violations.isEmpty)
    }

    @Test(arguments: SessionMessage.allCases)
    func lateMessageFromTheReplacedPreviewPluginLeavesItConnected(message: SessionMessage) async throws {
        let logicalSink = StubDisplaySink()
        let logs = LogCapture()
        let (display, linkServer, _) = makeEnvironment(
            logicalDisplaySink: logicalSink,
            viewRenderer: StubViewRenderer(jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()),
            packageRoot: { _ in URL(fileURLWithPath: "/tmp") },
            nap: { _ in },
            logHandler: logs.handler)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.start()
        try await startPreviewSession("a.alpha", on: display, linkServer: linkServer)
        try await startPreviewSession("b.beta", on: display, linkServer: linkServer)

        await emit(message, from: "a.alpha", on: linkServer)
        try await waitUntil { hasJudgedLateMessage(of: "a.alpha", in: logs) }

        // b.beta's next message goes on the same stream: once it takes effect, a.alpha's has been handled to the end.
        switch message {
        case .frame, .componentTree:
            await emit(message, from: "b.beta", on: linkServer)
        case .displayStop:
            await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
            try await waitUntil {
                await linkServer.notices(to: "b.beta")
                    .filter { $0 == .started(parameters: .current, fps: 30) }.count == 2
            }
            await emit(.frame, from: "b.beta", on: linkServer)
        }
        try await waitUntil { await logicalSink.submitted.count == 1 }

        #expect(await logicalSink.submitted.map(\.pluginID) == ["b.beta"])
        #expect(await linkServer.violations.isEmpty)
    }

    @Test
    func previewSwitchedTwiceKeepsBothFormerPluginsConnected() async throws {
        let logicalSink = StubDisplaySink()
        let logs = LogCapture()
        let (display, linkServer, _) = makeEnvironment(
            logicalDisplaySink: logicalSink, logHandler: logs.handler)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.start()
        try await startPreviewSession("a.alpha", on: display, linkServer: linkServer)
        try await startPreviewSession("b.beta", on: display, linkServer: linkServer)
        try await startPreviewSession("c.gamma", on: display, linkServer: linkServer)

        await emit(.frame, from: "a.alpha", on: linkServer)
        try await waitUntil { hasJudgedLateMessage(of: "a.alpha", in: logs) }
        await emit(.frame, from: "b.beta", on: linkServer)
        try await waitUntil { hasJudgedLateMessage(of: "b.beta", in: logs) }
        await emit(.frame, from: "c.gamma", on: linkServer)
        try await waitUntil { await logicalSink.submitted.count == 1 }

        #expect(await logicalSink.submitted.map(\.pluginID) == ["c.gamma"])
        #expect(await linkServer.violations.isEmpty)
    }

    @Test
    func pluginThatStoppedItselfAfterMovingToTheDeviceIsDisconnectedWhenItDrawsAgain() async throws {
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(logicalDisplaySink: logicalSink)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.start()
        try await startPreviewSession("a.alpha", on: display, linkServer: linkServer)

        // The device becomes ready: the host ends the preview session to move the plugin to the device slot.
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await display.handleDeviceAvailable()
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable)))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha")
                .filter { $0 == .started(parameters: .current, fps: 30) }.count == 2
        }
        await linkServer.emitControl(.displayStopRequested(pluginID: "a.alpha"))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.pluginRequested))
        }

        await emit(.frame, from: "a.alpha", on: linkServer)
        try await waitUntil { await !linkServer.violations.isEmpty }
    }

    @Test
    func reconnectedPluginDrawingBeforeAskingForTheScreenIsDisconnected() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emit(.connected(pluginID: "a.alpha"))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.handleDeviceUnavailable()

        await linkServer.emit(.closed(pluginID: "a.alpha"))
        await linkServer.emit(.connected(pluginID: "a.alpha"))

        // The frame carries the new connection's link, whether or not the connection events have been consumed.
        await emit(.frame, from: "a.alpha", on: linkServer)
        try await waitUntil { await !linkServer.violations.isEmpty }
        #expect(await displaySink.submitted.isEmpty)
    }

    @Test
    func pluginThatKeepsDrawingAfterItsSessionEndedIsNotLoggedForEveryFrame() async throws {
        let logs = LogCapture()
        let (display, linkServer, displaySink) = makeEnvironment(logHandler: logs.handler)
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.handleDeviceUnavailable()

        // The frame stream keeps only the newest element, so each pass delivers at most one frame.
        await eventuallyHolds("a second line about the dropped frames", timeout: .seconds(30)) {
            await emit(.frame, from: "a.alpha", on: linkServer)
            return logs.messages().filter { $0.contains("dropped id=a.alpha ") }.count >= 2
        }

        let lines = logs.messages().filter { $0.contains("dropped id=a.alpha ") }
        #expect(lines.count == 2)
        #expect(lines.last?.hasSuffix("total=100") == true)
        #expect(await linkServer.violations.isEmpty)
    }

    @Test
    func pluginWhoseSessionEndsWhileItMovesToTheDeviceIsNotToldItStarted() async throws {
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(logicalDisplaySink: logicalSink)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.start()
        try await startPreviewSession("a.alpha", on: display, linkServer: linkServer)

        // The device is lost while the preview surface the plugin is leaving is still being released.
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await logicalSink.holdDeactivation()
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil { await logicalSink.deactivationHeldCount == 1 }
        await display.handleDeviceUnavailable()
        await logicalSink.releaseDeactivation()

        // Control messages are served in order: this answer comes after the move has returned.
        await displaySink.setActivation(.deviceUnavailable)
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.startDenied(.deviceUnavailable))
        }
        #expect(await linkServer.notices(to: "a.alpha").last == .stopped(.deviceUnavailable))
    }

    @Test(arguments: LogicalAdmissionRow.allCases)
    func logicalSurfaceAdmitsOnlyThePreviewedPlugin(row: LogicalAdmissionRow) async throws {
        let logicalSink = StubDisplaySink()
        let (display, linkServer, _) = makeEnvironment(logicalDisplaySink: logicalSink)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.start()
        switch row {
        case .previewed:
            await display.setPreviewedPlugin("a.alpha")
        case .notPreviewed:
            break
        }

        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))

        switch row {
        case .previewed:
            try await waitUntil {
                await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
            }
            // The session does land on the logical surface: the frame is forwarded from the logical-surface output.
            await linkServer.emitFrame(
                DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
            try await waitUntil { await logicalSink.submitted.count == 1 }
        case .notPreviewed:
            try await waitUntil {
                await linkServer.notices(to: "a.alpha").contains(.startDenied(.deviceUnavailable))
            }
            #expect(await logicalSink.activateFPSRequests.isEmpty)
        }
    }

    @Test
    func previewRequestAnnouncesDisplayAvailableAndReleaseEndsLogicalSession() async throws {
        let logicalSink = StubDisplaySink()
        let (display, linkServer, _) = makeEnvironment(logicalDisplaySink: logicalSink)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.start()

        // Selecting preview tells the plugin the display surface is available; the following displayStart lands on the logical surface.
        await display.setPreviewedPlugin("a.alpha")
        #expect(await linkServer.displayAvailableSent == ["a.alpha"])
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await logicalSink.submitted.count == 1 }

        // Cancel preview: the logical session yields with a terminal state, with no broadcast.
        await display.setPreviewedPlugin(nil)
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable))
        }
        #expect(await linkServer.displayAvailableBroadcastCount == 0)
    }

    @Test
    func previewedPluginInspectsViaLogicalSurfaceWhileDeviceSlotHeld() async throws {
        // The real device shows a.alpha: the application with preview focus b.beta falls to the inspection surface -- a non-destructive preview,
        // and a.alpha's device session is kept as is.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(logicalDisplaySink: logicalSink)
        let states = DisplayStateCollector()
        await states.collect(await display.makeStateStream())
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        await display.setPreviewedPlugin("b.beta")
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }

        // Two slots coexist: the device slot is still a.alpha, and the inspection surface belongs to b.beta; b's frames go through the inspection output,
        // and the device output receives none.
        try await waitUntil { await states.latest()?.logicalHolder == "b.beta" }
        #expect(await states.latest()?.holder == "a.alpha")
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "b.beta", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await logicalSink.submitted.count == 1 }
        #expect(await displaySink.submitted.isEmpty)
        #expect(await linkServer.notices(to: "a.alpha").contains { notice in
            if case .stopped = notice { return true }
            return false
        } == false)
    }

    @Test
    func busyDenialStandsForNonPreviewedPluginEvenWithInspectionSurface() async throws {
        // The presence of the inspection surface does not relax the occupancy arbitration of the device slot: non-inspection targets are still busy, with zero inspection activations.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(logicalDisplaySink: logicalSink)
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 45))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 45))
        }

        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.startDenied(.busy))
        }
        #expect(await logicalSink.activateFPSRequests.isEmpty)
        #expect(await linkServer.violations.isEmpty)
    }

    @Test
    func logicalHolderPromotesToDeviceSlotWhenItFrees() async throws {
        // The device slot is freed (the holder's connection closed) and the device is in the loop: the inspection holder is promoted -- terminal state +
        // displayAvailable, a new application lands on the device surface, and frames switch to the device output.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(logicalDisplaySink: logicalSink)
        await display.start()
        await display.handleDeviceAvailable()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.setPreviewedPlugin("b.beta")
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }

        await linkServer.emit(.closed(pluginID: "a.alpha"))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.stopped(.deviceUnavailable))
        }
        try await waitUntil { await linkServer.displayAvailableSent.contains("b.beta") }

        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").filter { notice in
                if case .started = notice { return true }
                return false
            }.count == 2
        }
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "b.beta", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await displaySink.submitted.count == 1 }
    }

    @Test(.bug(id: "plugin-preview-probe-left-streaming", "Ignoring a display invitation must not leave the device in streaming mode"))
    func unclaimedPreviewInvitationLeavesTheDeviceOnItsDashboard() async throws {
        let logicalSink = StubDisplaySink()
        let (display, linkServer, sink) = makeEnvironment(logicalDisplaySink: logicalSink)
        await display.start()
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.setPreviewedPlugin("a.alpha")
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        await sink.setActivation(.active(fps: 30, parameters: .current))
        await display.handleDeviceAvailable()
        #expect(await linkServer.notices(to: "a.alpha").last == .stopped(.deviceUnavailable))
        #expect(await sink.deactivateCount == 1)
        await display.stop()
        #expect(await sink.deactivateCount == 1)
    }

    @Test
    func logicalSessionSurvivesDeviceLoss() async throws {
        // The inspection surface is a display surface internal to the host: device loss only ends the device slot session, and the preview picture being shown continues.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(logicalDisplaySink: logicalSink)
        let states = DisplayStateCollector()
        await states.collect(await display.makeStateStream())
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.setPreviewedPlugin("b.beta")
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }

        await display.handleDeviceUnavailable()
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable))
        }
        try await waitUntil { await states.latest()?.holder == nil }
        #expect(await states.latest()?.logicalHolder == "b.beta")
        // b received no terminal state, and frames continue through the inspection output. The device surface honestly reports unavailable: the reclaim probe
        // driven by frame flow comes up empty, and the inspection session is kept in place.
        await displaySink.setActivation(.deviceUnavailable)
        #expect(await linkServer.notices(to: "b.beta").contains { notice in
            if case .stopped = notice { return true }
            return false
        } == false)
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "b.beta", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await logicalSink.submitted.count == 1 }
        #expect(await displaySink.submitted.isEmpty)
    }

    @Test
    func inspectedPluginReturnsToDeviceSlotOnceDeviceFaceRecovers() async throws {
        // Recovery path of inspection-surface stickiness: after a first grant hits a transient failure of the device surface and lands on the inspection surface, during frame
        // flow it probes for promotion on a throttle -- not depending on the ready edge (a transient failure produces no edge). The device endpoint stays
        // ready, only the device surface briefly cannot open.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(
            configuration: .init(logicalPromotionProbeInterval: 0),
            logicalDisplaySink: logicalSink)
        await display.start()
        await display.handleDeviceAvailable()
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.setPreviewedPlugin("a.alpha")
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        // The device surface is unavailable: frames still go to the inspection surface, the probe comes up empty, and the inspection session is kept in place.
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await logicalSink.submitted.count == 1 }
        #expect(await displaySink.submitted.isEmpty)

        // The device surface recovers: the next frame's probe sends the inspection holder to the device slot.
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable))
        }
        try await waitUntil { await linkServer.displayAvailableSent.contains("a.alpha") }

        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").filter { notice in
                if case .started = notice { return true }
                return false
            }.count == 2
        }
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await displaySink.submitted.count == 1 }
    }

    @Test(.bug(id: "plugin-display-promotion-probes-device-without-ready-endpoint",
               "When the device endpoint is not ready, the inspection holder's frames still go on to open a device display session"))
    func promotionProbeWaitsForAReadyDeviceEndpoint() async throws {
        // The device endpoint is not ready (never connected, left ready, before departure): the probe driven by frame flow does not touch the device surface --
        // that link belongs to no endpoint at the moment, and a session opened would have no one to release it. The inspection session is kept in place
        // (ADR 0008 decision 10 "the inspection surface does not take part in device slot competition").
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(
            configuration: .init(logicalPromotionProbeInterval: 0),
            logicalDisplaySink: logicalSink)
        await display.start()
        await displaySink.setActivation(.deviceUnavailable)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.setPreviewedPlugin("a.alpha")
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        let activationsBeforeFrames = await displaySink.activateFPSRequests.count

        // Send a few more frames: every frame reaches the probe's throttle point.
        for count in 1...3 {
            await linkServer.emitFrame(
                DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
            try #require(await eventuallyHolds { await logicalSink.submitted.count == count })
        }

        #expect(await logicalSink.submitted.count >= 1)
        #expect(await displaySink.activateFPSRequests.count == activationsBeforeFrames)
        #expect(await linkServer.notices(to: "a.alpha").contains { notice in
            if case .stopped = notice { return true }
            return false
        } == false)
        await display.stop()
    }

    @Test
    func pluginChannelEdgeDoesNotOpenADeviceSession() async throws {
        // The plugin channel on the real device is the result of opening a display session, not a request to "view the plugin on the device":
        // when the channel edge arrives, with the device slot idle and the device surface available, no device session is opened for the inspection holder either.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(logicalDisplaySink: logicalSink)
        await display.start()
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.setPreviewedPlugin("a.alpha")
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        let deviceActivations = await displaySink.activateFPSRequests.count
        await display.handleDisplayChannel(.plugin)
        // wait-exempt: a quiet period: plugin channel edge opens no device session for 50 ms.
        for _ in 0..<50 {
            let activations = await displaySink.activateFPSRequests.count
            let stopped = await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable))
            if activations != deviceActivations || stopped { break }
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(await displaySink.activateFPSRequests.count == deviceActivations)
        #expect(await !linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable)))
    }

    @Test
    func deviceLeavingReleasesTheDeviceSessionAndClosesTheDeviceFaceUntilReady() async throws {
        // Releasing the session hands the picture back to the dashboard through the device link, and must happen before the link closes: when the call returns the session is already released.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(
            configuration: .init(logicalPromotionProbeInterval: 0),
            logicalDisplaySink: logicalSink)
        let states = DisplayStateCollector()
        await states.collect(await display.makeStateStream())
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.handleDisplayChannel(.plugin)
        await display.setPreviewedPlugin("b.beta")
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }

        await display.handleDeviceLeaving()
        #expect(await displaySink.deactivateCount == 1)
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable)))
        try await waitUntil { await states.latest()?.channel == nil }

        // The link then disconnects: there is no session to collect.
        await display.handleDeviceUnavailable()
        #expect(await displaySink.deactivateCount == 1)

        // Before the device is ready again, neither displayStart nor inspection promotion lands on the device surface.
        await linkServer.emitControl(.displayStartRequested(pluginID: "c.gamma", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "c.gamma").contains(.startDenied(.deviceUnavailable))
        }
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "b.beta", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await logicalSink.submitted.count == 1 }
        #expect(await displaySink.activateFPSRequests.count == 1)

        // The device is ready: the inspection holder is promoted.
        await display.handleDeviceAvailable()
        try await waitUntil { await displaySink.activateFPSRequests.count == 2 }
    }

    @Test
    func deviceInputRoutesToPhysicalHolderWhileInspectedPluginHoldsLogicalSurface() async throws {
        // Device input is routed with the device slot session: a plugin under inspection receives no input (the inspection surface has no device).
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink) = makeEnvironment(logicalDisplaySink: logicalSink)
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 45))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 45))
        }
        await display.setPreviewedPlugin("b.beta")
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }

        await display.deliverDeviceInput(
            makeDisplayInput(kind: .joystickDirection, value: 1, element: 0, eventID: 11))
        try await waitUntil { await linkServer.joystickEvents(to: "a.alpha").count == 1 }
        #expect(await linkServer.joystickEvents(to: "b.beta").isEmpty)
    }

    @Test
    func componentTreeRenderReachesSinkAndPreviewStream() async throws {
        let jpeg = DevicePluginDisplayFrameFixture.baselineJPEG()
        let (display, linkServer, displaySink) = makeEnvironment(
            viewRenderer: StubViewRenderer(jpeg: jpeg),
            packageRoot: { _ in URL(fileURLWithPath: "/tmp") },
            nap: { _ in })
        let previews = PreviewFrameCollector()
        await previews.collect(display.previewFrames)
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        await linkServer.emitView(DevicePluginViewEvent(
            pluginID: "a.alpha",
            view: .text("hello", style: .body, tone: .normal)))

        // The rendering result is forwarded the same as frames: the device output and the preview stream are the same bytes.
        try await waitUntil { await displaySink.submitted.count == 1 }
        #expect(await displaySink.submitted.first?.jpeg == jpeg)
        try await waitUntil { await previews.frames.count == 1 }
        #expect(await previews.frames.first?.jpeg == jpeg)
        #expect(await previews.frames.first?.parameters == .current)
    }

    @Test
    func invalidFrameIsRejectedAndSessionContinues() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil { await !linkServer.sentNotices.isEmpty }

        // A bad frame with the wrong size: reported at payload level, the connection stays.
        let wrongSize = DevicePluginDisplayFrameFixture.baselineJPEG(width: 100, height: 100)
        await linkServer.emitFrame(DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: wrongSize))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.frameRejected(.sizeMismatch))
        }
        #expect(await linkServer.violations.isEmpty)

        // The next qualified frame is forwarded normally -- a dropped bad frame leaves no trace.
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await displaySink.submitted.count == 1 }
    }

    @Test
    func displayStopEndsSessionAndNonHolderStopViolates() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil { await !linkServer.sentNotices.isEmpty }

        // displayStop from a non-holder is a sequencing violation.
        await linkServer.emitControl(.displayStopRequested(pluginID: "b.beta"))
        try await waitUntil { await !linkServer.violations.isEmpty }

        await linkServer.emitControl(.displayStopRequested(pluginID: "a.alpha"))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.pluginRequested))
        }

        // After stopping on its own, the plugin's frames are violations again.
        await linkServer.emitFrame(
            DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil { await linkServer.violations.count == 2 }
    }

    @Test
    func connectionClosedReleasesHolder() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await linkServer.emit(.connected(pluginID: "a.alpha"))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil { await !linkServer.sentNotices.isEmpty }

        await linkServer.emit(.closed(pluginID: "a.alpha"))
        // Connection events and control messages go through two independent streams: wait until the release lands before sending the next application, otherwise
        // the new application may be ruled busy ahead of the release.
        try await waitUntil { await displaySink.deactivateCount == 1 }

        // The holder's connection closing releases: a new application is no longer busy.
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(where: {
                if case .started = $0 { return true }
                return false
            })
        }
    }

    @Test
    func hostStopNotifiesHolderWithHostStopping() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil { await !linkServer.sentNotices.isEmpty }

        await display.stop()
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.hostStopping)))
    }

    @Test
    func holderReDisplayStartReauthorizesWithCurrentDeviceFacts() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 45))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 45))
        }

        // After device-side facts change, displayStart again: re-authorize by the current facts, and parameters and tiers refresh accordingly.
        let limited = DevicePluginDisplayParameters(
            width: 480, height: 800, logicalWidth: 800, logicalHeight: 480,
            format: "jpeg", maxFrameBytes: 524_288)
        await displaySink.setActivation(.active(fps: 15, parameters: limited))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 45))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: limited, fps: 15))
        }
        #expect(await linkServer.violations.isEmpty)
    }

    @Test
    func holderReDisplayStartDeniedWhenDeviceUnavailableEndsSession() async throws {
        let logs = LogCapture()
        let (display, linkServer, displaySink) = makeEnvironment(logHandler: logs.handler)
        let states = DisplayStateCollector()
        await states.collect(await display.makeStateStream())
        await display.start()
        await displaySink.setActivation(.active(fps: 45, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }

        await displaySink.setActivation(.deviceUnavailable)
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.startDenied(.deviceUnavailable))
        }

        // On denied the original session terminates with it.
        try await waitUntil { await states.latest()?.holder == nil }
        // The host ended it, so a frame already on its way is late rather than a violation.
        await emit(.frame, from: "a.alpha", on: linkServer)
        try await waitUntil { logs.messages().contains { $0.contains("frame dropped id=a.alpha ") } }
        #expect(await displaySink.submitted.isEmpty)
        #expect(await linkServer.violations.isEmpty)
    }

    // MARK: - Display source switching (plugin-link-v1"Display source switching")

    private static let displayCandidates = [
        DisplayCandidate(pluginID: "a.alpha", displayName: "Alpha"),
        DisplayCandidate(pluginID: "b.beta", displayName: "Beta"),
    ]
    private static let nameCardJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])

    /// A sleep surface that does no real waiting: the name screen and dwell are driven explicitly by the case.
    private static let immediateNap: @Sendable (TimeInterval) async throws -> Void = { _ in }
    private static let sleepingNap: @Sendable (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }

    private func makeSelectedEnvironment(
        configuration: DevicePluginDisplayCoordinator.Configuration = .init(
            nameCardDelay: 0, nameCardMinimumDuration: 0),
        nap: @escaping @Sendable (TimeInterval) async throws -> Void = immediateNap,
        logicalDisplaySink: StubDisplaySink? = nil,
        renderer: any DevicePluginViewRenderer = StubViewRenderer(jpeg: Self.nameCardJPEG),
        speaker: StubSpeakerSink = StubSpeakerSink(),
        logHandler: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) async -> (
        display: DevicePluginDisplayCoordinator,
        linkServer: StubLinkServer,
        displaySink: StubDisplaySink,
        states: DisplayStateCollector
    ) {
        let linkServer = StubLinkServer()
        let displaySink = StubDisplaySink()
        let display = DevicePluginDisplayCoordinator(
            linkServer: linkServer,
            displaySink: displaySink,
            speakerSink: speaker,
            logicalDisplaySink: logicalDisplaySink,
            viewRenderer: renderer,
            packageRoot: { _ in URL(fileURLWithPath: "/tmp", isDirectory: true) },
            nameCardCaption: { "no screen" },
            configuration: configuration,
            logHandler: logHandler,
            nap: nap)
        let states = DisplayStateCollector()
        await states.collect(await display.makeStateStream())
        await display.start()
        await display.handleDeviceAvailable()
        await display.updateCandidates(Self.displayCandidates)
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        return (display, linkServer, displaySink, states)
    }

    @Test(.bug(id: "simulated-endpoint-shown-source-always-unknown",
               "On an endpoint whose display surface does not report the channel, the shown value published by the on-screen display service is always unknown: when the simulated device takes over, the plugin list has no \"On device\" mark"))
    func selectNextCyclesBuiltinThroughCandidatesBackToBuiltin() async throws {
        // The name screen does not take part: this case pins that the device session is not rebuilt, and plugins all display on time.
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap)

        // An endpoint that reports the channel: shown is unknown before the device confirms.
        await display.handleDeviceAvailable(reportsDisplayChannel: true)
        #expect(await states.latest()?.shown == nil)
        // An endpoint that does not report the channel: shown is just the host's decided value.
        await display.handleDeviceAvailable(reportsDisplayChannel: false)
        try await waitUntil { await states.latest()?.shown == .builtin }

        // First press: built-in → first candidate; after the plugin applies it lands on the device slot.
        await display.selectNextSource()
        try await waitUntil { await states.latest()?.selection == .plugin("a.alpha") }
        #expect(await linkServer.displayAvailableSent == ["a.alpha"])
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }
        #expect(await states.latest()?.shown == .plugin("a.alpha"))

        // Second press: switch to the next candidate; the device session is kept -- no new activate, no deactivate.
        await display.selectNextSource()
        try await waitUntil { await states.latest()?.selection == .plugin("b.beta") }
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil { await states.latest()?.holder == "b.beta" }
        #expect(await states.latest()?.shown == .plugin("b.beta"))
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.switched)))
        #expect(await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30)))
        #expect(await displaySink.activateFPSRequests == [30])
        #expect(await displaySink.deactivateCount == 0)

        // Third press: last candidate → built-in source, and the device session is released.
        await display.selectNextSource()
        try await waitUntil { await states.latest()?.selection == .builtin }
        try await waitUntil { await states.latest()?.holder == nil }
        #expect(await states.latest()?.shown == .builtin)
        #expect(await linkServer.notices(to: "b.beta").contains(.stopped(.switched)))
        #expect(await displaySink.deactivateCount == 1)
        await display.stop()
    }

    @Test
    func selectionGatesTheScreenSlot() async throws {
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap)
        await display.selectNextSource()
        await display.selectNextSource()
        await display.selectNextSource()
        try await waitUntil { await states.latest()?.selection == .builtin }

        // When the built-in source is selected the plugin's application gets busy, and the device is not touched.
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil { await linkServer.notices(to: "b.beta").contains(.startDenied(.busy)) }
        #expect(await displaySink.activateFPSRequests.isEmpty)
        await display.stop()
    }

    @Test
    func nameCardShowsForSelectedPluginThatDoesNotDisplay() async throws {
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment()
        await display.selectNextSource()
        try await waitUntil { await states.latest()?.nameCard == "a.alpha" }
        #expect(await states.latest()?.holder == nil)
        #expect(await displaySink.submitted.map(\.pluginID) == ["a.alpha"])

        // During the name screen device keys are dropped: there is no protocol session to receive them.
        await display.deliverDeviceInput(DevicePluginDisplayInputEvent(
            kind: .key, eventID: 1, sampledMilliseconds: 0, element: 1, value: 1, inputGeneration: 1))
        #expect(await linkServer.sentKeyEvents.isEmpty)
        await display.stop()
    }

    @Test
    func fastDisplayStartShowsNoNameCard() async throws {
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap)
        await display.selectNextSource()
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }
        #expect(await states.latest()?.nameCard == nil)
        #expect(await displaySink.submitted.isEmpty)
        await display.stop()
    }

    @Test(.bug(id: "plugin-display-selected-plugin-stuck-on-name-card",
               "When the selected plugin is displaying on the inspection surface, the real device stays on its name screen and the plugin picture goes to the preview only"))
    func selectingPluginHoldingTheInspectionSurfaceMovesItToTheDeviceSlot() async throws {
        // The real device shows a.alpha, and the plugin page is previewing b.beta. Select b.beta: the inspection session is sticky,
        // the plugin re-applies only after receiving the terminal state; the host first ends its inspection session, then invites it to display.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, _, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 0.3, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap,
            logicalDisplaySink: logicalSink)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }
        await display.setPreviewedPlugin("b.beta")
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil { await states.latest()?.logicalHolder == "b.beta" }

        await display.selectNextSource()
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.stopped(.deviceUnavailable))
        }
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil { await states.latest()?.holder == "b.beta" }
        #expect(await states.latest()?.logicalHolder == nil)
        #expect(await states.latest()?.nameCard == nil)
        // While b.beta is displayed on the inspection surface, its name screen has never appeared on the real device.
        #expect(await states.states.allSatisfy { !($0.nameCard == "b.beta" && $0.logicalHolder == "b.beta") })
        await display.stop()
    }

    @Test(.bug(id: "plugin-display-selected-plugin-stuck-on-name-card",
               "When the selected plugin is displaying on the inspection surface, the real device stays on its name screen and the plugin picture goes to the preview only"))
    func nameCardYieldsToSelectedPluginDisplayingOnTheInspectionSurface() async throws {
        // When the selected plugin applies for the real device the device surface blips and the session falls to the inspection surface; the device surface then recovers, with no ready edge
        // to depend on. When the name screen's wait expires it is still displaying: no name screen appears on the real device -- the name screen would
        // occupy the device slot and block its way back to the real device.
        let logicalSink = StubDisplaySink()
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 0.3, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap,
            logicalDisplaySink: logicalSink)
        await logicalSink.setActivation(.active(fps: 30, parameters: .current))
        await display.setPreviewedPlugin("a.alpha")
        await display.selectNextSource()
        await displaySink.setActivation(.deviceUnavailable)
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.logicalHolder == "a.alpha" }
        await displaySink.setActivation(.active(fps: 30, parameters: .current))

        // The name screen's wait expires: it is still displaying on the inspection surface, and no name screen appears on the real device.
        await eventuallyHolds(timeout: .milliseconds(600)) { await states.latest()?.nameCard == nil }
        #expect(await states.latest()?.nameCard == nil)
        #expect(await states.latest()?.logicalHolder == "a.alpha")

        // Its next frame drives the throttled probe for inspection promotion: the device surface has recovered, the host ends the inspection session and invites it
        // to apply again (the inspection session is sticky, and the plugin re-applies only after receiving the terminal state).
        await linkServer.emitFrame(DevicePluginFrameEvent(
            pluginID: "a.alpha", jpeg: DevicePluginDisplayFrameFixture.baselineJPEG()))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable))
        }
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }
        #expect(await states.latest()?.logicalHolder == nil)
        #expect(await states.latest()?.nameCard == nil)
        #expect(await states.states.allSatisfy { !($0.nameCard == "a.alpha" && $0.logicalHolder == "a.alpha") })
        await display.stop()
    }

    @Test
    func framesArrivingDuringNameCardMinimumAreHeldThenFlushed() async throws {
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 0, nameCardMinimumDuration: 0.3),
            nap: Self.sleepingNap)
        await display.selectNextSource()
        try await waitUntil { await states.latest()?.nameCard == "a.alpha" }
        let jpeg = DevicePluginDisplayFrameFixture.baselineJPEG()
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }
        await linkServer.emitFrame(DevicePluginFrameEvent(pluginID: "a.alpha", jpeg: jpeg))
        var held = 0
        // wait-exempt: a quiet period: within the name screen's dwell period the plugin's frame stays held for 50 ms.
        while held < 50, await displaySink.submitted.count == 1 {
            try await Task.sleep(for: .milliseconds(1))
            held += 1
        }

        // Within the dwell period: the device shows the name screen frame, and the plugin's frames are held back first.
        #expect(await displaySink.submitted.count == 1)
        try await waitUntil { await displaySink.submitted.count == 2 }
        #expect(await displaySink.submitted.last?.jpeg == jpeg)
        await display.stop()
    }

    @Test
    func hostSleepEndsTheScreenSessionAndWakeRestoresTheSelection() async throws {
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap)
        await display.selectNextSource()
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }
        #expect(await displaySink.activateFPSRequests == [30])

        await display.setHostDisplayPower(.asleep)
        // State and notification are two streams: wait for the state itself, and do not infer from the arrival of a notification that the state collector has already consumed.
        try await waitUntil { await states.latest()?.hostDisplayAsleep == true }
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable))
        }
        #expect(await displaySink.deactivateCount == 1)

        // While the screen is off the application is rejected, and the device is not touched.
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").filter {
                if case .startDenied(.deviceUnavailable) = $0 { return true }
                return false
            }.count == 1
        }
        #expect(await displaySink.activateFPSRequests == [30])

        // Wake restores the selected source: invite again.
        let announced = await linkServer.displayAvailableSent.count
        await display.setHostDisplayPower(.awake)
        try await waitUntil { await linkServer.displayAvailableSent.count == announced + 1 }
        await display.stop()
    }

    @Test
    func selectedPluginLeavingCandidatesFallsBackToBuiltin() async throws {
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap)
        await display.selectNextSource()
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }

        await display.updateCandidates([Self.displayCandidates[1]])
        try await waitUntil { await states.latest()?.selection == .builtin }
        try await waitUntil { await states.latest()?.holder == nil }
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.switched)))
        #expect(await displaySink.deactivateCount == 1)
        await display.stop()
    }

    @Test
    func selectedPluginVoluntaryStopShowsItsNameCard() async throws {
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap)
        await display.selectNextSource()
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }

        await linkServer.emitControl(.displayStopRequested(pluginID: "a.alpha"))
        try await waitUntil { await states.latest()?.nameCard == "a.alpha" }
        #expect(await states.latest()?.holder == nil)
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.pluginRequested)))
        #expect(await displaySink.deactivateCount == 0)
        await display.stop()
    }

    @Test(.bug(id: "display-stop-blocked-by-name-card", "Stopping a selected plugin must silence it while the Mac renderer is stalled"))
    func selectedPluginStopsBeforeItsNameCardCanRender() async throws {
        let renderer = SuspendedCardRenderer()
        let speaker = StubSpeakerSink()
        let (display, server, sink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap, renderer: renderer, speaker: speaker)
        await display.selectNextSource()
        await server.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try #require(await eventuallyHolds { await states.latest()?.holder == "a.alpha" })
        await server.emitControl(.displayStopRequested(pluginID: "a.alpha"))
        try #require(await eventuallyHolds { await renderer.isRendering })

        #expect(await speaker.stopCount == 1)
        #expect(await server.notices(to: "a.alpha").last == .stopped(.pluginRequested))
        await server.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        await eventuallyHolds("the plugin can start again while the old name card is rendering") {
            await server.notices(to: "a.alpha").filter { $0 == .started(parameters: .current, fps: 30) }.count == 2
        }
        await renderer.finish()
        await display.stop()
        #expect(await sink.submitted.isEmpty)
    }

    @Test(.bug(id: "display-sleep-during-name-card", "Sleep must release a display opened for a pending name card"))
    func sleepReleasesTheSurfaceWhileTheFirstNameCardIsRendering() async throws {
        let renderer = SuspendedCardRenderer()
        let (display, _, sink, _) = await makeSelectedEnvironment(renderer: renderer)
        await display.selectNextSource()
        try #require(await eventuallyHolds { await renderer.isRendering })
        await display.setHostDisplayPower(.asleep)
        #expect(await sink.deactivateCount == 1)
        await renderer.finish()
        await display.stop()
        #expect(await sink.submitted.isEmpty)
        #expect(await sink.deactivateCount == 1)
    }

    @Test(.bug(id: "display-cancelled-card-activation", "An activation reply must still release the previous endpoint after takeover"))
    func lateNameCardActivationReleasesOnlyTheOldEndpoint() async throws {
        let (display, _, physical, _) = await makeSelectedEnvironment()
        await physical.holdActivation()
        await display.selectNextSource()
        try #require(await eventuallyHolds { await physical.activationHeldCount == 1 })
        await display.handleDeviceUnavailable()
        let simulator = StubDisplaySink()
        await simulator.setActivation(.active(fps: 30, parameters: .current))
        await display.handleDeviceAvailable(sink: simulator, reportsDisplayChannel: false)
        try #require(await eventuallyHolds { await !simulator.submitted.isEmpty })
        await physical.releaseActivation()
        await eventuallyHolds { await physical.deactivateCount == 1 }
        #expect(await physical.submitted.isEmpty)
        #expect(await simulator.deactivateCount == 0)
        await display.stop()
    }

    @Test
    func selectedPluginsNameCardReplacesAnotherPluginsLiveScreen() async throws {
        let (display, linkServer, displaySink, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 0, nameCardMinimumDuration: 0))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await states.latest()?.holder == "a.alpha" }

        // Select B, B is not displayed: the name screen replaces A's live picture, and the device session is not rebuilt.
        await display.selectNextSource()
        try await waitUntil { await states.latest()?.selection == .plugin("b.beta") }
        try await waitUntil { await states.latest()?.nameCard == "b.beta" }
        #expect(await states.latest()?.holder == nil)
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.switched)))
        #expect(await displaySink.activateFPSRequests == [30])
        #expect(await displaySink.deactivateCount == 0)
        await display.stop()
    }

    @Test
    func nameCardHoldWindowOnlyHoldsTheSelectedPluginsFrames() async throws {
        let linkServer = StubLinkServer()
        let displaySink = StubDisplaySink()
        let previewSink = StubDisplaySink()
        let display = DevicePluginDisplayCoordinator(
            linkServer: linkServer,
            displaySink: displaySink,
            speakerSink: StubSpeakerSink(),
            logicalDisplaySink: previewSink,
            viewRenderer: StubViewRenderer(jpeg: Self.nameCardJPEG),
            packageRoot: { _ in URL(fileURLWithPath: "/tmp", isDirectory: true) },
            nameCardCaption: { "no screen" },
            configuration: .init(nameCardDelay: 0, nameCardMinimumDuration: 0.3),
            nap: Self.sleepingNap)
        let states = DisplayStateCollector()
        await states.collect(await display.makeStateStream())
        await display.start()
        await display.handleDeviceAvailable()
        await display.updateCandidates(Self.displayCandidates)
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await previewSink.setActivation(.active(fps: 30, parameters: .current))
        await display.setPreviewedPlugin("c.gamma")

        // B's name screen occupies the device slot; C is displayed on the inspection surface.
        await display.updateCandidates([Self.displayCandidates[1]])
        await display.selectNextSource()
        try await waitUntil { await states.latest()?.nameCard == "b.beta" }
        await linkServer.emitControl(.displayStartRequested(pluginID: "c.gamma", fps: 30))
        try await waitUntil { await states.latest()?.logicalHolder == "c.gamma" }

        // C's frames do not belong to B's dwell window, and go to the preview and inspection surface immediately.
        let jpeg = DevicePluginDisplayFrameFixture.baselineJPEG()
        await linkServer.emitFrame(DevicePluginFrameEvent(pluginID: "c.gamma", jpeg: jpeg))
        try await waitUntil { await previewSink.submitted.count == 1 }
        #expect(await previewSink.submitted.first?.pluginID == "c.gamma")
        #expect(await displaySink.submitted.map(\.pluginID) == ["b.beta"])
        await display.stop()
    }

    // MARK: - Display source enter/leave window

    /// a.alpha is live on the device, KEY4 selects b.beta, and b.beta asks for the screen. Pair with a name screen
    /// delay long enough that the screen changes hands directly.
    private func requestHandoverToBeta(
        on display: DevicePluginDisplayCoordinator, linkServer: StubLinkServer
    ) async throws {
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.selectNextSource()
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
    }

    @Test
    func lateFrameFromThePluginSwitchedAwayByKey4LeavesItConnected() async throws {
        let logs = LogCapture()
        let (display, linkServer, displaySink, _) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 60, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap,
            logHandler: logs.handler)
        try await requestHandoverToBeta(on: display, linkServer: linkServer)
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.switched)))

        await emit(.frame, from: "a.alpha", on: linkServer)
        try await waitUntil { hasJudgedLateMessage(of: "a.alpha", in: logs) }
        await emit(.frame, from: "b.beta", on: linkServer)
        try await waitUntil { await displaySink.submitted.count == 1 }

        #expect(await displaySink.submitted.map(\.pluginID) == ["b.beta"])
        #expect(await linkServer.violations.isEmpty)
        await display.stop()
    }

    @Test
    func pluginWhoseSessionEndsWhileTheScreenIsHandedOverIsNotToldItStarted() async throws {
        let speakerSink = StubSpeakerSink()
        let (display, linkServer, _, _) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 60, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap,
            speaker: speakerSink)

        // The device is lost while the former holder's sound is still being stopped.
        await speakerSink.holdStop()
        try await requestHandoverToBeta(on: display, linkServer: linkServer)
        try await waitUntil { await speakerSink.stopHeldCount == 1 }
        await display.handleDeviceUnavailable()
        await speakerSink.releaseStop()

        // Control messages are served in order: this answer comes after the handover has returned.
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.startDenied(.busy))
        }
        #expect(await linkServer.notices(to: "b.beta") == [.stopped(.deviceUnavailable)])
        await display.stop()
    }

    @Test
    func pluginThatDisconnectsWhileTakingOverTheScreenCanTakeItAfterReconnecting() async throws {
        let speakerSink = StubSpeakerSink()
        let (display, linkServer, _, states) = await makeSelectedEnvironment(
            configuration: .init(nameCardDelay: 60, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap,
            speaker: speakerSink)

        // The name screen replaces the new holder inside the same device session, before started is sent.
        await speakerSink.holdStop()
        try await requestHandoverToBeta(on: display, linkServer: linkServer)
        try await waitUntil { await speakerSink.stopHeldCount == 1 }
        await linkServer.emit(.closed(pluginID: "b.beta"))
        try await waitUntil { await states.latest()?.nameCard == "b.beta" }
        await speakerSink.releaseStop()

        await linkServer.emit(.connected(pluginID: "b.beta"))
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil { await states.latest()?.holder == "b.beta" }
        await display.stop()
    }

    @Test
    func enteringReplaysTheInputQueuedBeforeTheSessionStarts() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await displaySink.holdActivation()

        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await displaySink.activationHeldCount == 1 }

        // The device resets the input generation immediately on entering streaming; the host session is not established yet, so events are queued first.
        await display.deliverDeviceInput(makeDisplayInput(
            kind: .reset, value: 0, element: 0, eventID: 1, generation: 4))
        await display.deliverDeviceInput(makeDisplayInput(
            kind: .key, value: 1, element: 2, eventID: 2, generation: 4))
        // wait-exempt: a quiet period: queued input is not delivered while activation is held for 100 ms.
        for _ in 0..<100 {
            let keys = await linkServer.sentKeyEvents
            let joysticks = await linkServer.sentJoystickEvents
            let notices = await linkServer.sentNotices
            if !keys.isEmpty || !joysticks.isEmpty || !notices.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await linkServer.sentKeyEvents.isEmpty)
        #expect(await linkServer.sentJoystickEvents.isEmpty)
        #expect(await linkServer.sentNotices.isEmpty)

        // After the session is established they are replayed in order: reset arrives first, and the event number and generation keep the device-side facts.
        await displaySink.releaseActivation()
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        try await waitUntil { await linkServer.keyEvents(to: "a.alpha").count == 1 }
        let joystick = await linkServer.joystickEvents(to: "a.alpha")
        #expect(joystick.map(\.fact) == [.reset])
        #expect(joystick.first?.generation == 4)
        let keys = await linkServer.keyEvents(to: "a.alpha")
        #expect(keys.map(\.key) == [.key2])
        #expect(keys.first?.pressed == true)
        #expect(keys.first?.generation == 4)
        await display.stop()
    }

    @Test
    func handoverDropsInputArrivingWhileTheNewHolderStarts() async throws {
        let linkServer = StubLinkServer()
        let displaySink = StubDisplaySink()
        let previewSink = StubDisplaySink()
        let speakerSink = StubSpeakerSink()
        let display = DevicePluginDisplayCoordinator(
            linkServer: linkServer,
            displaySink: displaySink,
            speakerSink: speakerSink,
            logicalDisplaySink: previewSink,
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap)
        await display.start()
        await display.handleDeviceAvailable()
        await display.updateCandidates(Self.displayCandidates)
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await previewSink.setActivation(.active(fps: 30, parameters: .current))

        // A holds the device slot, B is on the inspection surface.
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        await display.setPreviewedPlugin("b.beta")
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: nil))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }

        // Select B: the host first ends B's session on the inspection surface, B re-applies after receiving the terminal state, and the handover replaces A.
        // Stop the speaker during the handover window; stopping it creates the window.
        await speakerSink.holdStop()
        await display.selectNextSource()
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.stopped(.deviceUnavailable))
        }
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil { await speakerSink.stopHeldCount == 1 }

        // Input inside the window is not given to A (already yielded) nor made up for B (the session is not established yet).
        await display.deliverDeviceInput(makeDisplayInput(
            kind: .key, value: 1, element: 2, eventID: 11, generation: 3))
        // wait-exempt: a quiet period: handover window drops input without delivery for 100 ms.
        for _ in 0..<100 {
            let keys = await linkServer.sentKeyEvents
            let joysticks = await linkServer.sentJoystickEvents
            if !keys.isEmpty || !joysticks.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await linkServer.sentKeyEvents.isEmpty)
        #expect(await linkServer.sentJoystickEvents.isEmpty)

        await speakerSink.releaseStop()
        // B's first started comes from the inspection surface; only after the handover's started arrives does entering the window close out.
        try await waitUntil {
            await linkServer.notices(to: "b.beta").filter { notice in
                if case .started = notice { return true }
                return false
            }.count == 2
        }
        try await Task.sleep(for: .milliseconds(50))
        // Input after settling is routed to B; the one inside the window is not made up.
        await display.deliverDeviceInput(makeDisplayInput(
            kind: .key, value: 0, element: 2, eventID: 12, generation: 3))
        try await waitUntil { await linkServer.keyEvents(to: "b.beta").count == 1 }
        #expect(await linkServer.keyEvents(to: "b.beta").first?.pressed == false)
        #expect(await linkServer.keyEvents(to: "a.alpha").isEmpty)
        await display.stop()
    }

    @Test
    func leavingCutoverDropsInputAndDefersTheNewSelection() async throws {
        let linkServer = StubLinkServer()
        let displaySink = StubDisplaySink()
        let display = DevicePluginDisplayCoordinator(
            linkServer: linkServer,
            displaySink: displaySink,
            speakerSink: StubSpeakerSink(),
            configuration: .init(nameCardDelay: 10, nameCardMinimumDuration: 0),
            nap: Self.sleepingNap)
        await display.start()
        await display.handleDeviceAvailable()
        await display.updateCandidates([Self.displayCandidates[0]])
        await displaySink.setActivation(.active(fps: 30, parameters: .current))

        await display.selectNextSource()
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        // Back to the built-in source: the release is held, creating a leave window. The source-switch call itself must wait for the release to complete,
        // so it is put in a separate task, letting the test continue driving during the window.
        await displaySink.holdDeactivation()
        let leave = Task { await display.selectNextSource() }
        try await waitUntil { await displaySink.deactivationHeldCount == 1 }
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.switched)))

        // Input inside the window is dropped directly: the device may still be streaming, and the plugin session has ended.
        await display.deliverDeviceInput(makeDisplayInput(
            kind: .key, value: 1, element: 1, eventID: 31, generation: 3))
        // wait-exempt: a quiet period: leaving window drops input without delivery for 100 ms.
        for _ in 0..<100 {
            if await !linkServer.sentKeyEvents.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await linkServer.sentKeyEvents.isEmpty)

        // Switching the selected source inside the window: the invitation is deferred until settling, and the plugin's application at this moment gets a business rejection.
        await display.updateCandidates(Self.displayCandidates)
        let announced = await linkServer.displayAvailableSent.count
        await display.selectNextSource()
        await display.selectNextSource()
        // wait-exempt: a quiet period: displayAvailable invitation stays deferred during leaving for 50 ms.
        for _ in 0..<50 {
            if await linkServer.displayAvailableSent.count != announced { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await linkServer.displayAvailableSent.count == announced)
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.startDenied(.deviceUnavailable))
        }

        // After settling, invite again by the selection at that time; when B re-applies it enters the new session.
        await displaySink.releaseDeactivation()
        await leave.value
        #expect(await linkServer.displayAvailableSent.contains("b.beta"))
        await linkServer.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "b.beta").contains(.started(parameters: .current, fps: 30))
        }
        #expect(await linkServer.sentKeyEvents.isEmpty)
        await display.stop()
    }

    @Test
    func deviceLossCancelsTheEntryWindowAndReleasesTheStaleActivation() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await displaySink.holdActivation()

        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await displaySink.activationHeldCount == 1 }
        await display.deliverDeviceInput(makeDisplayInput(
            kind: .key, value: 1, element: 2, eventID: 1, generation: 2))

        // The device goes offline while opening is in flight: the window is invalidated and queued input is dropped.
        await display.handleDeviceUnavailable()
        await displaySink.releaseActivation()
        try await waitUntil { await displaySink.deactivateCount == 1 }
        #expect(await linkServer.notices(to: "a.alpha").isEmpty)
        #expect(await linkServer.sentKeyEvents.isEmpty)

        // After the device recovers a new application establishes the session normally; the queued events of the previous round are not replayed.
        await display.handleDeviceAvailable()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }
        #expect(await linkServer.sentKeyEvents.isEmpty)
        await display.stop()
    }

    @Test(.bug(id: "display-reopen-after-real-disconnect", "A disconnected plugin's pending activation must not reach its next connection"))
    func disconnectDuringActivationReleasesTheScreenForAnotherPlugin() async throws {
        let (display, server, sink) = makeEnvironment()
        await display.start()
        await sink.setActivation(.active(fps: 30, parameters: .current))
        await sink.holdActivation()
        await server.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try #require(await eventuallyHolds { await sink.activationHeldCount == 1 })
        await server.emit(.closed(pluginID: "a.alpha"))
        await server.emit(.connected(pluginID: "a.alpha"))
        await sink.releaseActivation()
        await server.emitControl(.displayStartRequested(pluginID: "b.beta", fps: 30))
        await eventuallyHolds { await server.notices(to: "b.beta") == [.started(parameters: .current, fps: 30)] }
        #expect(await server.notices(to: "a.alpha").isEmpty)
        #expect(await sink.deactivateCount == 1)
        await display.stop()
    }

    @Test
    func reauthorizationMonitorTransitionDoesNotTripTheDeviceSwitchGuard() async throws {
        let (display, linkServer, displaySink) = makeEnvironment()
        await display.start()
        await displaySink.setActivation(.active(fps: 30, parameters: .current))
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").contains(.started(parameters: .current, fps: 30))
        }

        // When re-authorizing, the device surface goes back to monitor first and then into streaming: this monitor is a confirmation of the host's
        // own action, and must not reclaim the session as the device unilaterally changing lanes.
        await displaySink.holdActivation()
        await linkServer.emitControl(.displayStartRequested(pluginID: "a.alpha", fps: 30))
        try await waitUntil { await displaySink.activationHeldCount == 1 }
        await display.handleDisplayChannel(.monitor)
        // wait-exempt: a quiet period: monitor transition during re-authorization triggers no reclaim for 50 ms.
        for _ in 0..<50 {
            let deactivates = await displaySink.deactivateCount
            let stopped = await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable))
            if deactivates != 0 || stopped { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await displaySink.deactivateCount == 0)
        #expect(await linkServer.notices(to: "a.alpha").contains(.stopped(.deviceUnavailable)) == false)

        await displaySink.releaseActivation()
        try await waitUntil {
            await linkServer.notices(to: "a.alpha").filter { notice in
                if case .started = notice { return true }
                return false
            }.count == 2
        }
        #expect(await displaySink.deactivateCount == 0)
        await display.stop()
    }
}
