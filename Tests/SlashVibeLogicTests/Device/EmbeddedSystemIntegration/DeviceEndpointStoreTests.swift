import Foundation
import os
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure
@testable import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeDeviceRuntimeCore
@testable import SlashVibeDeviceClient

@MainActor
@Suite
struct DeviceEndpointStoreTests {
    @Test
    func appStartupDisconnectAndReconnectMapIntoScreenEndpointState() throws {
        let store = DeviceEndpointStore()
        let screenID = DeviceEndpointStore.primaryScreenEndpointID

        #expect(store.snapshot[screenID]?.status == .disconnected)
        #expect(store.snapshot[screenID]?.bindingGeneration == .initial)
        #expect(store.snapshot[screenID]?.descriptor.role == .screen)

        store.ingestScreenConnectionState(ScreenConnectionState(phase: .discovering))
        #expect(store.snapshot[screenID]?.bindingGeneration == .initial)
        #expect(store.snapshot[screenID]?.status == .connecting)

        store.ingestScreenConnectionState(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: EndpointBindingGeneration(rawValue: 1)
        ))
        let firstGeneration = try #require(store.snapshot[screenID]?.bindingGeneration)
        let ready = try #require(store.snapshot[screenID])
        #expect(ready.bindingGeneration == firstGeneration)
        #expect(ready.status == .ready)
        #expect(ready.descriptor.deviceInstanceIdentity == nil)

        store.ingestScreenConnectionState(ScreenConnectionState(
            phase: .disconnected,
            bindingGeneration: firstGeneration
        ))
        #expect(store.snapshot[screenID]?.status == .disconnected)
        #expect(store.snapshot[screenID]?.descriptor.deviceInstanceIdentity == nil)

        store.ingestScreenConnectionState(ScreenConnectionState(
            phase: .connecting,
            bindingGeneration: firstGeneration.advanced()
        ))
        #expect(store.snapshot[screenID]?.bindingGeneration.rawValue == firstGeneration.rawValue + 1)
        #expect(store.snapshot[screenID]?.status == .connecting)

        // Neither discovering nor open-failed issues a new generation.
        let fresh = DeviceEndpointStore()
        fresh.ingestScreenConnectionState(ScreenConnectionState(phase: .discovering))
        fresh.ingestScreenConnectionState(ScreenConnectionState(
            phase: .failed,
            reason: "open failed"
        ))
        #expect(fresh.snapshot[screenID]?.bindingGeneration == .initial)
        #expect(fresh.snapshot[screenID]?.status == .failed)
    }

    @Test
    func independentReadersSeeCommittedBindingsWithoutWaitingForPresentation() async throws {
        let store = DeviceEndpointStore()
        var fast = store.makeEndpointStream().makeAsyncIterator()
        var slow = store.makeEndpointStream().makeAsyncIterator()
        #expect(await fast.next()?.screen?.status == .disconnected)

        let first = EndpointBindingGeneration(rawValue: 1)
        var info = deviceInfo()
        info.transportKind = .loopback
        let ready = ScreenConnectionState(phase: .ready, deviceInfo: info, bindingGeneration: first)
        let applied = await Task.detached { store.ingestScreenConnectionState(ready) }.value
        #expect(applied.accepted)
        let value = try #require(await fast.next())
        #expect(value.screen == applied.currentEndpoint)
        #expect(value.screen?.status == .ready)
        #expect(value.isLoopback)

        store.ingestScreenConnectionState(.init(phase: .disconnected, bindingGeneration: first))
        store.ingestScreenConnectionState(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: first.advanced()))
        #expect(!store.ingestScreenConnectionState(ready).accepted)
        let latest = try #require(await slow.next())
        #expect(latest.screen?.bindingGeneration == first.advanced())
        #expect(!latest.isLoopback)
        #expect(await fast.next() == latest)
        var replay = store.makeEndpointStream().makeAsyncIterator()
        #expect(await replay.next() == latest)
    }

    @Test
    func simulatedKeysTravelTheDeviceInboundPathAndStopOnceTheRealDeviceTakesOver() async throws {
        // When the simulated device is the device endpoint, its keys take the same path as the real device's inbound events; once the real device is ready it yields,
        // and input reported afterwards with the old generation is rejected by the inbound gate (ADR 0008, "Device endpoint mutual exclusion" decision).
        let transport = EndpointTransportDouble()
        let simulated = SimulatedEndpointStub()
        let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
        let endpoint = ActiveDeviceEndpoint(
            transport: transport, projectionPublisher: simulated, diagnostics: NoInputDiagnostics(),
            pluginInput: NoInputDiagnostics(), simulated: simulated)
        endpoint.follow(arbitration.stream)
        var physicalControlEvents: [PhysicalControlEventKind] = []
        let coordinator = makeScreenCoordinator(
            transport: endpoint,
            store: DeviceEndpointStore(),
            publisher: endpoint,
            physicalControlEventHandler: { physicalControlEvents.append($0) }
        )
        await coordinator.start()

        arbitration.continuation.yield(.simulator)
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }
        let simulatedGeneration = try #require(coordinator.snapshot.connectionState.bindingGeneration)
        simulated.emit(.physicalInput(physicalInput(.key3Down, sequence: 1)), generation: simulatedGeneration)
        simulated.emit(.physicalInput(physicalInput(.key3Up, sequence: 2)), generation: simulatedGeneration)
        try await eventually { physicalControlEvents == [.dismissSelected] }

        // After the real device is ready, arbitration switches back to it: the availability observer watches the runtime port's own connection state.
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: EndpointBindingGeneration(rawValue: 1)
        ))
        arbitration.continuation.yield(.physicalDevice)
        try await eventually { coordinator.snapshot.connectionState.deviceInfo?.transportKind == .cdc }
        try await eventually { simulated.bindingGeneration == nil }
        simulated.emit(.physicalInput(physicalInput(.key3Down, sequence: 3)), generation: simulatedGeneration)
        simulated.emit(.physicalInput(physicalInput(.key3Up, sequence: 4)), generation: simulatedGeneration)
        // wait-exempt: a quiet period: stale simulated keys produce no event for 50 ms.
        for _ in 0..<50 where physicalControlEvents == [.dismissSelected] {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(physicalControlEvents == [.dismissSelected])

        await coordinator.stop()
    }

    enum MappingRevocation: CaseIterable, Sendable { case newBaseline, tutorial }

    @Test(arguments: MappingRevocation.allCases)
    func aMappedChainStopsOnRevocationWithoutAnotherKeyPress(_ reason: MappingRevocation) async throws {
        let transport = EndpointTransportDouble()
        let started = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let runner = KeymapStepRunner(perform: { step in
            #expect(step == .wait(1))
            started.signal()
            do { try await Task.sleep(for: .seconds(10)) }
            catch { stopped.signal() }
            return nil
        }, isAccessibilityTrusted: { true })
        let coordinator = ScreenCoordinator(
            voiceCoordinator: makeTestVoiceCoordinator(),
            transport: transport,
            projectionPublisher: EndpointProjectionPublisherDouble(),
            endpointStore: DeviceEndpointStore(),
            keymap: {
                var mapping = Keymap()
                mapping.set(.steps([.wait(1), .text("stale")]), for: .single(.key2, .tap), app: nil)
                return mapping
            },
            keymapStepRunner: runner
        )
        let generation = EndpointBindingGeneration(rawValue: 1)
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation))
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }
        transport.emit(.physicalInput(physicalInput(.key2Down)), generation: generation)
        transport.emit(.physicalInput(physicalInput(.key2Up, sequence: 2, sampleMilliseconds: 2)), generation: generation)
        #expect(receivedBeforeRedraw(started))
        switch reason {
        case .newBaseline: transport.emit(.inputStateInvalidated, generation: generation)
        case .tutorial: coordinator.practice.tutorial = DeviceTutorialCoordinator()
        }
        #expect(receivedBeforeRedraw(stopped))
        await coordinator.stop()
    }

    @Test
    func displayCoordinatorStillIngestsInboundEventsAfterStopStartCycle() async throws {
        // Gate deactivation guard (logout → re-login): stop cancels inbound consumption and start resubscribes;
        // physical input after re-login is routed to physicalControlEventHandler as usual — if the inbound stream were burnt out,
        // keys after re-login would never arrive.
        let transport = EndpointTransportDouble()
        var physicalControlEvents: [PhysicalControlEventKind] = []
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            physicalControlEventHandler: { physicalControlEvents.append($0) }
        )

        let generation1 = EndpointBindingGeneration(rawValue: 1)
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation1
        ))
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }
        transport.emit(.physicalInput(physicalInput(.key3Down)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key3Up, sampleMilliseconds: 2)), generation: generation1)
        try await eventually {
            physicalControlEvents == [.dismissSelected]
        }

        await coordinator.stop()
        await coordinator.start()
        try await eventually { transport.startCallCount == 2 }
        #expect(coordinator.snapshot.connectionState.phase != .ready)
        #expect(coordinator.snapshot.lastAppliedSequence == nil)
        let generation2 = EndpointBindingGeneration(rawValue: 2)
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation2
        ))
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }
        transport.emit(.physicalInput(physicalInput(.key3Down, sequence: 3, sampleMilliseconds: 3)), generation: generation2)
        transport.emit(.physicalInput(physicalInput(.key3Up, sequence: 4, sampleMilliseconds: 4)), generation: generation2)
        try await eventually {
            physicalControlEvents == [.dismissSelected, .dismissSelected]
        }

        await coordinator.stop()
    }

    @Test(.bug(id: "screen-restart-stale-question"))
    func restartingScreenDoesNotPublishTheOldQuestionBeforeTheFirstMonitorUpdate() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let screen = makeScreenCoordinator(transport: transport, store: DeviceEndpointStore(),
                                           publisher: publisher, taskObservation: observation)
        let first = EndpointBindingGeneration(rawValue: 1)
        let old = writableQuestionPresence(sessionKey: "before-logout")
        observation.emit(.init(presences: [old.id: old]))
        await screen.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: first))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil }
        await screen.stop()

        observation.beginNewSession()
        await screen.start()
        try await eventually { transport.startCallCount == 2 }
        let second = first.advanced()
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: second))
        try await eventually { publisher.lastEnvelope?.bindingGeneration == second }
        let firstPublication = try #require(publisher.envelopes.first { $0.bindingGeneration == second })
        let board = try #require(firstPublication.snapshot.taskBoard)
        #expect(board.cards.isEmpty)

        let current = writableQuestionPresence(sessionKey: "after-login", title: "New question")
        observation.emit(.init(presences: [current.id: current]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.title == "New question" }
        await screen.stop()
    }

    @Test
    func disconnectBoundaryCancelsHeldGesturesAndRejectsOldRelease() async throws {
        let transport = EndpointTransportDouble()
        var stops = 0
        var events: [PhysicalControlEventKind] = []
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(),
            physicalControlEventHandler: { events.append($0) },
            undoCurrentInputHandler: { stops += 1 }
        )
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation
        ))
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }
        transport.emit(.physicalInput(physicalInput(.key3Down)), generation: generation)
        transport.emit(.physicalInput(physicalInput(.key2Down)), generation: generation)
        try await eventually { events == [.pressSecondary] }
        transport.emit(ScreenConnectionState(phase: .disconnected, bindingGeneration: generation))
        try await eventually { coordinator.snapshot.connectionState.phase == .disconnected }
        // wait-exempt: a quiet period: the keys held across the disconnect raise no event for 1100 ms, past the gesture timers.
        for _ in 0..<110 where stops == 0 && events == [.pressSecondary] {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(stops == 0)
        #expect(events == [.pressSecondary])
        await coordinator.stop()

        // Keys held during a disconnect are not replayed; a release from the old generation cannot end the key after reconnecting either.
        let replayTransport = EndpointTransportDouble()
        var replayEvents: [PhysicalControlEventKind] = []
        let replayCoordinator = makeScreenCoordinator(
            transport: replayTransport, store: DeviceEndpointStore(),
            physicalControlEventHandler: { replayEvents.append($0) },
            newConversationChordHandler: { _ in })
        await replayCoordinator.start()
        try await eventually { replayTransport.startCallCount == 1 }
        let oldGeneration = EndpointBindingGeneration(rawValue: 1)
        let newGeneration = EndpointBindingGeneration(rawValue: 2)
        replayTransport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: oldGeneration
        ))
        try await eventually { replayCoordinator.snapshot.connectionState.phase == .ready }
        replayTransport.emit(.physicalInput(physicalInput(.key2Down)), generation: oldGeneration)
        // wait-exempt: a quiet period: a held key raises no event for 50 ms.
        for _ in 0..<50 where replayEvents.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        #expect(replayEvents.isEmpty)
        replayTransport.emit(ScreenConnectionState(phase: .disconnected, bindingGeneration: oldGeneration))
        try await eventually { replayCoordinator.snapshot.connectionState.phase == .disconnected }
        replayTransport.emit(.physicalInput(physicalInput(.key2Up)), generation: oldGeneration)
        replayTransport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: newGeneration
        ))
        try await eventually { replayCoordinator.snapshot.connectionState.bindingGeneration == newGeneration }
        replayTransport.emit(.physicalInput(physicalInput(.key2Up)), generation: oldGeneration)
        replayTransport.emit(.physicalInput(physicalInput(.key2Up)), generation: newGeneration)
        // wait-exempt: a quiet period: the releases raise no event for 50 ms.
        for _ in 0..<50 where replayEvents.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        #expect(replayEvents.isEmpty)
        replayTransport.emit(.physicalInput(physicalInput(.key2Down, sequence: 3)), generation: newGeneration)
        replayTransport.emit(.physicalInput(physicalInput(.key2Up, sequence: 4)), generation: newGeneration)
        try await eventually { replayEvents == [.pressSecondary] }
        await replayCoordinator.stop()
        #expect(replayEvents == [.pressSecondary])
    }

    @Test
    func physicalInputDeduplicatesRetriesAllowsRecoveryRepressAndReleasesAcrossGenerationChange() async throws {
        let transport = EndpointTransportDouble()
        let store = DeviceEndpointStore()
        var physicalControlEvents: [PhysicalControlEventKind] = []
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: store,
            physicalControlEventHandler: { physicalControlEvents.append($0) }
        )

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation1 = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation1
        ))
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }

        transport.emit(.physicalInput(physicalInput(.key1Down)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key1Down)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key2Down)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key2Down)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key2Up)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key3Down)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key3Down)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key3Up)), generation: generation1)
        try await eventually {
            physicalControlEvents == [.pushToTalkPressed, .pressSecondary, .dismissSelected]
        }

        transport.emit(
            .physicalInput(physicalInput(
                .key1Down,
                sequence: 2,
                sampleMilliseconds: 2
            )),
            generation: generation1
        )
        try await eventually {
            physicalControlEvents == [.pushToTalkPressed, .pressSecondary, .dismissSelected, .pushToTalkPressed]
        }

        let generation2 = EndpointBindingGeneration(rawValue: 2)
        transport.emit(ScreenConnectionState(
            phase: .connecting,
            bindingGeneration: generation2
        ))
        try await eventually {
            physicalControlEvents == [
                .pushToTalkPressed,
                .pressSecondary,
                .dismissSelected,
                .pushToTalkPressed,
                .pushToTalkReleased,
            ]
        }

        transport.emit(.physicalInput(physicalInput(.key1Down)), generation: generation1)
        transport.emit(.physicalInput(physicalInput(.key1Up)), generation: generation1)
        #expect(physicalControlEvents == [
            .pushToTalkPressed,
            .pressSecondary,
            .dismissSelected,
            .pushToTalkPressed,
            .pushToTalkReleased,
        ])

        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation2
        ))
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }
        transport.emit(.physicalInput(physicalInput(.key1Up)), generation: generation2)
        transport.emit(.physicalInput(physicalInput(.key1Down)), generation: generation2)
        transport.emit(.physicalInput(physicalInput(.key1Up)), generation: generation2)
        try await eventually {
            physicalControlEvents == [
                .pushToTalkPressed,
                .pressSecondary,
                .dismissSelected,
                .pushToTalkPressed,
                .pushToTalkReleased,
                .pushToTalkPressed,
                .pushToTalkReleased,
            ]
        }

        await coordinator.stop()
    }

    @Test(.bug(id: "docs/pitfalls/codex-screen-offline.md", "Disconnect must release approval without waiting for the UI"))
    func approvalRouteIsRevokedBeforeTheScreenCanRedraw() async throws {
        let transport = EndpointTransportDouble()
        let screen = makeScreenCoordinator(transport: transport, store: DeviceEndpointStore(),
                                           publisher: EndpointProjectionPublisherDouble())
        let changes = screen.inputAvailability
        let revoked = DispatchSemaphore(value: 0)
        let reader = Task.detached {
            for await available in changes where !available {
                revoked.signal()
                return
            }
        }
        defer { reader.cancel() }
        await screen.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation))
        try await eventually { screen.snapshot.connectionState.phase == .ready }
        transport.emit(.init(phase: .disconnected, bindingGeneration: generation))
        #expect(receivedBeforeRedraw(revoked))
        await screen.stop()
    }

    @Test
    func newDeviceCanReconnectAndReportBatteryWhileThePreviousScreenIsStillVisible() async throws {
        let transport = EndpointTransportDouble()
        let store = DeviceEndpointStore()
        let displayed = EndpointBindingGeneration(rawValue: 1)
        let replacement = displayed.advanced()
        let received = DispatchSemaphore(value: 0)
        let samples = OSAllocatedUnfairLock(initialState: [EndpointBindingGeneration]())
        let coordinator = makeScreenCoordinator(transport: transport, store: store, txBatteryHandler: { _, binding in
            samples.withLock { $0.append(binding) }
            received.signal()
        })
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: displayed))
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }
        let availability = coordinator.inputAvailability
        let updates = coordinator.makeSnapshotStream()
        let reconnected = DispatchSemaphore(value: 0)
        let reader = Task.detached {
            var sawLoss = false
            for await available in availability {
                if !available { sawLoss = true }
                guard available && sawLoss else { continue }
                let report = USBTXBattery(freshness: .fresh, isValid: true, percent: 60,
                                          isCharging: false, hasExternalPower: false, ageMilliseconds: 0)
                transport.emit(.txBattery(report), generation: displayed)
                transport.emit(.txBattery(report), generation: replacement)
                break
            }
            for await snapshot in updates where snapshot.connectionState.bindingGeneration == replacement {
                reconnected.signal()
                return
            }
        }
        defer { reader.cancel() }
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: displayed))
        transport.emit(.init(phase: .disconnected, bindingGeneration: displayed))
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: replacement))
        #expect(receivedBeforeRedraw(received))
        #expect(samples.withLock { $0 } == [replacement])
        #expect(store.endpointState.screen?.bindingGeneration == replacement)
        #expect(receivedBeforeRedraw(reconnected))
        #expect(coordinator.snapshot.connectionState.bindingGeneration == replacement)
        await coordinator.stop()
    }

    @Test(.bug(id: "screen-navigation-after-revocation",
               "A queued page change must not reach the host after the Screen disconnects"))
    func disconnectDiscardsNavigationAlreadyQueuedForPresentation() async throws {
        let transport = EndpointTransportDouble()
        let screen = makeScreenCoordinator(transport: transport, store: DeviceEndpointStore())
        let generation = EndpointBindingGeneration(rawValue: 1)
        await screen.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation))
        try await eventually { screen.snapshot.connectionState.phase == .ready }

        // The active reader observes the page and the disconnect before the slow reader resumes.
        var slow = screen.makeSnapshotStream().makeAsyncIterator()
        #expect(await slow.next()?.connectionState.phase == .ready)
        let updates = screen.makeSnapshotStream()
        let ingested = DispatchSemaphore(value: 0)
        let revoked = DispatchSemaphore(value: 0)
        let reader = Task.detached {
            for await snapshot in updates {
                if snapshot.navigationState?.page == .list { ingested.signal() }
                if snapshot.connectionState.phase == .disconnected {
                    revoked.signal()
                    return
                }
            }
        }
        defer { reader.cancel() }
        transport.emit(.navigationState(.init(page: .list)), generation: generation)
        try #require(receivedBeforeRedraw(ingested))
        #expect(screen.snapshot.navigationState?.page == .list)
        transport.emit(.init(phase: .disconnected, bindingGeneration: generation))
        try #require(receivedBeforeRedraw(revoked))
        #expect(screen.snapshot.navigationState == nil)
        let latest = try #require(await slow.next())
        #expect(latest.connectionState.phase == .disconnected)
        #expect(latest.navigationState == nil)
        await screen.stop()
    }

    private func receivedBeforeRedraw(_ signal: DispatchSemaphore) -> Bool {
        signal.wait(timeout: .now() + 2) == .success
    }

    @Test
    func aSlowApprovalReaderStillSeesLossBeforeReconnect() async throws {
        let store = DeviceEndpointStore()
        let generation = EndpointBindingGeneration(rawValue: 1)
        let changes: AsyncStream<Bool>
        do {
            let binding = ScreenInputBinding()
            changes = binding.inputAvailability
            var next = generation
            for _ in 0..<5 {
                let ready = ScreenConnectionState(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: next)
                _ = binding.commit(ready, to: store)
                _ = binding.commit(.init(phase: .disconnected, bindingGeneration: next), to: store)
                #expect(binding.commit(ready, to: store) == nil)
                next = next.advanced()
            }
            let latest = ScreenConnectionState(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: next)
            _ = binding.commit(latest, to: store)
            _ = binding.commit(latest, to: store)
        }
        var observer = changes.makeAsyncIterator()
        #expect(await observer.next() == false)
        #expect(await observer.next() == true)
    }

    @Test
    func disconnectRejectsLateReadyFromTheClosedBinding() throws {
        let store = DeviceEndpointStore()
        let screenID = DeviceEndpointStore.primaryScreenEndpointID
        let generation = EndpointBindingGeneration(rawValue: 1)
        let readyState = ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation
        )

        store.ingestScreenConnectionState(readyState)
        store.ingestScreenConnectionState(ScreenConnectionState(
            phase: .disconnected,
            bindingGeneration: generation
        ))
        let disconnected = try #require(store.snapshot[screenID])
        store.ingestScreenConnectionState(readyState)

        #expect(store.snapshot[screenID] == disconnected)
    }

    @Test
    func staleGenerationCannotReplaceCurrentCoordinatorState() async throws {
        let store = DeviceEndpointStore()
        let currentGeneration = EndpointBindingGeneration(rawValue: 2)
        let transport = EndpointTransportDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let coordinator = makeScreenCoordinator(transport: transport, store: store, publisher: publisher)

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: currentGeneration
        ))
        try await eventually { publisher.publishCallCount == 1 }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence != nil }
        let publishesBeforeStaleStates = publisher.publishCallCount

        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: EndpointBindingGeneration(rawValue: 1)
        ))
        transport.emit(ScreenConnectionState(
            phase: .degraded,
            bindingGeneration: EndpointBindingGeneration(rawValue: 1),
            reason: "late degraded"
        ))
        transport.emit(ScreenConnectionState(
            phase: .disconnected,
            bindingGeneration: EndpointBindingGeneration(rawValue: 1),
            reason: "late disconnected"
        ))
        // wait-exempt: a quiet period: stale-generation states do not change coordinator state for 100 ms.
        for _ in 0..<100 where coordinator.snapshot.connectionState.phase == .ready && publisher.publishCallCount == publishesBeforeStaleStates {
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(coordinator.snapshot.connectionState.phase == .ready)
        #expect(coordinator.snapshot.connectionState.bindingGeneration == currentGeneration)
        #expect(coordinator.snapshot.displayState.connection.phase == .ready)
        #expect(coordinator.snapshot.displayState.connection.hostConnected)
        #expect(store.snapshot[DeviceEndpointStore.primaryScreenEndpointID]?.status == .ready)
        #expect(store.snapshot[DeviceEndpointStore.primaryScreenEndpointID]?.bindingGeneration == currentGeneration)
        #expect(publisher.publishCallCount == publishesBeforeStaleStates)
        await coordinator.stop()

        // The observation port does not expose the old generation's capability surface: a stale ready is rejected, and the current endpoint is still in the connecting state.
        let observed = DeviceEndpointStore()
        let observation: any DeviceEndpointSource = observed
        let firstGeneration = EndpointBindingGeneration(rawValue: 1)
        observed.ingestScreenConnectionState(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: firstGeneration
        ))
        observed.ingestScreenConnectionState(ScreenConnectionState(
            phase: .connecting,
            bindingGeneration: firstGeneration.advanced()
        ))
        let ingestion = observed.ingestScreenConnectionState(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: firstGeneration
        ))
        let endpoint = try #require(observation.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID])
        #expect(!ingestion.accepted)
        #expect(ingestion.currentBindingGeneration == firstGeneration.advanced())
        #expect(ingestion.currentEndpoint == endpoint)
        #expect(endpoint.bindingGeneration == firstGeneration.advanced())
        #expect(endpoint.status == .connecting)
    }

    @Test
    func queuedOldGenerationInboundCannotPolluteNewReadyBinding() async throws {
        let transport = EndpointTransportDouble()
        let coordinator = makeScreenCoordinator(transport: transport, store: DeviceEndpointStore())
        let firstGeneration = EndpointBindingGeneration(rawValue: 1)
        let secondGeneration = firstGeneration.advanced()

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: firstGeneration
        ))
        try await eventually { coordinator.snapshot.connectionState.bindingGeneration == firstGeneration }

        transport.queueInbound(.navigationState(DisplayNavigationState(
            page: .detail, detailTaskID: 7, viewedSnapshotNumber: 1
        )), generation: firstGeneration)

        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: secondGeneration
        ))
        try await eventually { coordinator.snapshot.connectionState.bindingGeneration == secondGeneration }
        transport.flushQueuedInbound()
        // wait-exempt: a quiet period: queued old-generation inbound does not set navigationState for 100 ms.
        for _ in 0..<100 where coordinator.snapshot.navigationState == nil {
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(coordinator.snapshot.navigationState == nil)
        #expect(coordinator.snapshot.displayState.connection.phase == .ready)
        #expect(coordinator.snapshot.displayState.connection.hostConnected)

        let currentNavigation = DisplayNavigationState(page: .list)
        transport.emit(.navigationState(currentNavigation), generation: secondGeneration)
        try await eventually { coordinator.snapshot.navigationState == currentNavigation }
        await coordinator.stop()
    }
    @Test(arguments: [VoiceRoutingPolicy.focusedInput, .presentedDetail])
    func voicePolicyDoesNotChangeDetailObservation(_ policy: VoiceRoutingPolicy) async throws {
        let transport = EndpointTransportDouble()
        let publisher = EndpointProjectionPublisherDouble()
        var routes: [VoiceTarget] = []
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            publisher: publisher,
            voiceInputHandler: { _, target in routes.append(target) },
            voiceRoutingPolicy: policy
        )
        let generation = EndpointBindingGeneration(rawValue: 1)
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation
        ))
        try await eventually { coordinator.snapshot.connectionState.phase == .ready }
        let navigation = DisplayNavigationState(
            page: .detail, detailTaskID: 101, viewedSnapshotNumber: 41)
        transport.emit(.navigationState(navigation), generation: generation)
        try await eventually { coordinator.snapshot.navigationState == navigation }
        // Targeted press while parked on this task detail: dictation belongs to this task.
        transport.emit(.physicalInput(ScreenInputEvent(
            kind: .key1Down, sequence: 7, sampleMilliseconds: 1100,
            target: USBInputReport.Target(taskID: 101, snapshotNumber: 41)
        )), generation: generation)
        try await eventually { routes.count == 1 }
        #expect(routes == [policy == .focusedInput ? .focusedInput : .unresolvedDetail])
        #expect(coordinator.snapshot.navigationState == navigation)
        await coordinator.stop()
    }
    @Test
    func agentObservationReachesProductionProjectionWithoutLosingTaskBoard() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            publisher: publisher,
            taskObservation: observation
        )
        let generatedAt = Date(timeIntervalSince1970: 1_785_000_000)
        let older = taskPresence(
            sessionKey: "older",
            title: "Older task",
            lastActivityAt: generatedAt.addingTimeInterval(-10)
        )
        let newer = taskPresence(
            sessionKey: "newer",
            title: "Newer task",
            lastActivityAt: generatedAt
        )

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: EndpointBindingGeneration(rawValue: 1)
        ))
        observation.emit(AgentMonitorSnapshot(presences: [
            older.id: older,
            newer.id: newer,
        ]))

        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.count == 2 }
        let published = try #require(publisher.lastSnapshot)
        #expect(published.mode == .multiTaskBoard)
        #expect(published.taskBoard?.cards.map(\.title) == ["Newer task", "Older task"])
        #expect(published.taskBoard?.selectedCardID == published.taskBoard?.cards.first?.id)
        #expect(published.taskBoard?.tokenMetrics != nil)
        #expect(published.tokenMetrics == published.taskBoard?.tokenMetrics)
        await coordinator.stop()
    }
    @Test
    func pushedQuotaReachesTheScreenWithoutAChangeOfSession() async throws {
        struct Metrics: TokenMetricsStreamSource {
            let values: AsyncStream<TokenMetricsSnapshot>
            func makeTokenMetricsStream() async -> AsyncStream<TokenMetricsSnapshot> { values }
        }

        let updates = AsyncStream.makeStream(of: TokenMetricsSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        defer { updates.continuation.finish() }
        let transport = EndpointTransportDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let screen = makeScreenCoordinator(transport: transport, store: DeviceEndpointStore(), publisher: publisher,
                                           tokenMetrics: Metrics(values: updates.stream))
        await screen.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: .init(rawValue: 1)))
        try await eventually { publisher.lastSnapshot != nil }
        publisher.commitLatest()
        try await eventually { screen.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }

        let metrics = TokenMetricsSnapshot(providers: [
            TokenProviderMetricSnapshot(tokenID: 1, provider: .codexApp, name: "Codex", collapsedValue: 12,
                                        expandedPrimaryValue: 12, expandedSecondaryValue: 34, unit: "%", dataSource: "usage")
        ], selectedIndex: 0)
        updates.continuation.yield(metrics)
        try await eventually { publisher.lastSnapshot?.tokenMetrics == metrics }
        await screen.stop()
    }

    @Test
    func aRequestedPracticeBoardCanReachTheDeviceWhilePresentationIsBusy() async throws {
        let transport = EndpointTransportDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let coordinator = makeScreenCoordinator(transport: transport, store: DeviceEndpointStore(), publisher: publisher)
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(.init(phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: .init(rawValue: 1)))
        try await eventually { publisher.lastSnapshot != nil }
        let previous = try #require(publisher.lastSnapshot?.sequence)
        let board = TaskBoardSnapshot()
        coordinator.setTutorialBoard(board)
        // No unrelated refresh can deliver the practice board on behalf of the blocked UI.
        #expect(publisher.sentWhilePresentationWasBusy(after: previous))
        #expect(publisher.lastSnapshot?.taskBoard == board)
        await coordinator.sessionOrderingDidChange()
        await coordinator.stop()
    }

    @Test
    func switchingTheSessionOrderingRepublishesTheBoardInOneSnapshot() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let ordering = OSAllocatedUnfairLock(initialState: AgentSessionOrdering.newestResponse)
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            publisher: publisher,
            taskObservation: observation,
            sessionOrdering: { ordering.withLock { $0 } }
        )
        let now = Date()
        let done = endedPresence(sessionKey: "done", title: "Done",
                                 state: .completed(TurnCompletion(endedAt: now.addingTimeInterval(-30))))
        let failed = endedPresence(sessionKey: "failed", title: "Failed",
                                   state: .failed(TurnCompletion(endedAt: now.addingTimeInterval(-60))))

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: EndpointBindingGeneration(rawValue: 1)
        ))
        observation.emit(AgentMonitorSnapshot(presences: [done.id: done, failed.id: failed]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.map(\.title) == ["Done", "Failed"] }
        publisher.commitLatest()
        try await eventually {
            let snapshot = coordinator.snapshot
            return snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence
                && snapshot.displayState.snapshot == publisher.lastSnapshot
        }
        let publishesBeforeSwitch = publisher.publishCallCount
        let updates = coordinator.makeSnapshotStream()
        var displays = [coordinator.snapshot.displayState]
        var applied: UInt64?
        let screenObservation = Task {
            for await snapshot in updates {
                if snapshot.displayState != displays.last { displays.append(snapshot.displayState) }
                applied = snapshot.lastAppliedSequence
            }
        }
        defer { screenObservation.cancel() }

        ordering.withLock { $0 = .needsYouFirst }
        await coordinator.sessionOrderingDidChange()

        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.map(\.title) == ["Failed", "Done"] }
        publisher.commitLatest()
        try await eventually {
            applied == publisher.lastSnapshot?.sequence && displays.last?.snapshot == publisher.lastSnapshot
        }
        #expect(publisher.publishCallCount == publishesBeforeSwitch + 1)
        #expect(displays.count == 2)

        await coordinator.stop()
    }

    @Test
    func returningFromScreenDetailRestoresTheApplicationCapturedBeforeHandoff() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let jumpPort = SuspendedJumpPortDouble()
        let focus = ExternalApplicationFocusDouble(capturedProcessIdentifier: 42)
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            publisher: publisher,
            taskObservation: observation,
            externalAppFocus: focus,
            jumpPort: jumpPort
        )
        let anchor = JumpAnchor.application(.codexThread(id: "thread-return"))
        let presence = taskPresence(
            sessionKey: "handoff-return",
            title: "Open and return",
            lastActivityAt: Date(),
            jumpAnchor: anchor
        )

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation
        ))
        observation.emit(AgentMonitorSnapshot(presences: [presence.id: presence]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.count == 1 }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let published = try #require(publisher.lastSnapshot)
        let cardID = try #require(published.taskBoard?.cards.first?.id)
        let taskID = TaskCardInteractionIdentifiers.taskID(for: cardID)

        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .openHostSession,
            taskID: taskID,
            snapshotSequence: published.sequence
        )), generation: generation)
        try await eventually { jumpPort.openedAnchors == [anchor] }
        #expect(focus.capturedAnchors == [anchor])

        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .returnHostSession,
            taskID: taskID,
            snapshotSequence: published.sequence
        )), generation: generation)
        // wait-exempt: a quiet period: focus is not restored while the jump is still in flight for 30 ms.
        for _ in 0..<30 where focus.activatedProcessIdentifiers.isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(focus.activatedProcessIdentifiers.isEmpty)

        jumpPort.complete()
        try await eventually { focus.activatedProcessIdentifiers == [42] }

        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .returnHostSession,
            taskID: taskID,
            snapshotSequence: published.sequence
        )), generation: generation)
        // wait-exempt: a quiet period: a duplicate return does not restore focus again for 30 ms.
        for _ in 0..<30 where focus.activatedProcessIdentifiers == [42] {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(focus.activatedProcessIdentifiers == [42])
        await coordinator.stop()
    }

    @Test(.bug(id: "screen-handoff-main-loop"), arguments: [false, true])
    func hostControlReactsToDeviceInputBeforePresentationResumes(disconnectDuringOpen: Bool) async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let jumpPort = SuspendedJumpPortDouble()
        let focus = ExternalApplicationFocusDouble(capturedProcessIdentifier: 42)
        let scroll = EndpointScrollDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            publisher: publisher,
            taskObservation: observation,
            externalAppFocus: focus,
            jumpPort: jumpPort,
            hostScrollRouter: HostConversationScrollRouter(codex: scroll, claude: scroll)
        )
        let anchor = JumpAnchor.application(.codexThread(id: "thread-return"))
        let presence = taskPresence(
            sessionKey: "handoff-return",
            title: "Open and return",
            lastActivityAt: Date(),
            jumpAnchor: anchor
        )

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation
        ))
        observation.emit(AgentMonitorSnapshot(presences: [presence.id: presence]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.count == 1 }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let published = try #require(publisher.lastSnapshot)
        let cardID = try #require(published.taskBoard?.cards.first?.id)
        let taskID = TaskCardInteractionIdentifiers.taskID(for: cardID)

        let detailNavigation = DisplayNavigationState(
            page: .detail, detailTaskID: taskID, viewedSnapshotNumber: published.sequence)
        let scrolling = HostScrollDirective(
            direction: .down,
            target: USBInputReport.Target(taskID: taskID, snapshotNumber: published.sequence))
        // Hold the actual presentation executor. None of the signals below is
        // produced by the test driver, only by the downstream ports.
        func whilePresentationIsBlocked() {
            transport.emit(.navigationState(detailNavigation), generation: generation)
            transport.emit(.semanticInteraction(.init(
                kind: .openHostSession, taskID: taskID, snapshotSequence: published.sequence,
                operationNumber: 7)), generation: generation)
            guard jumpPort.entered.wait(timeout: .now() + 2) == .success else {
                Issue.record("Open waited for presentation")
                return
            }
            if disconnectDuringOpen {
                transport.emit(ScreenConnectionState(phase: .disconnected, bindingGeneration: generation))
                #expect(jumpPort.cancelled.wait(timeout: .now() + 2) == .success)
                jumpPort.complete()
                return
            }
            jumpPort.complete()
            #expect(transport.replied.wait(timeout: .now() + 2) == .success)
            transport.emit(.hostScroll(scrolling), generation: generation)
            #expect(scroll.moved.wait(timeout: .now() + 2) == .success)
            transport.emit(.semanticInteraction(.init(
                kind: .returnHostSession, taskID: taskID, snapshotSequence: published.sequence,
                operationNumber: 7)), generation: generation)
            #expect(focus.restored.wait(timeout: .now() + 2) == .success)
        }
        whilePresentationIsBlocked()
        if disconnectDuringOpen {
            await coordinator.stop()
            #expect(transport.userActionResults.isEmpty)
            #expect(focus.activatedProcessIdentifiers.isEmpty)
            #expect(scroll.pixels.isEmpty)
            return
        }
        #expect(transport.userActionResults == [
            .init(kind: .openHostSession, operationNumber: 7, taskID: taskID, outcome: .succeeded)
        ])
        #expect(focus.activatedProcessIdentifiers == [42])
        #expect(scroll.pixels.first.map { $0 > 0 } == true)
        await coordinator.stop()
    }

    @Test(arguments: [false, true])
    func hostScrollWaitsForJumpSuccessAndStopsWhenScreenReturns(navigationFirst: Bool) async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let jumpPort = SuspendedJumpPortDouble()
        let focus = ExternalApplicationFocusDouble(capturedProcessIdentifier: 42)
        let scroll = EndpointScrollDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            publisher: publisher,
            taskObservation: observation,
            externalAppFocus: focus,
            jumpPort: jumpPort,
            hostScrollRouter: HostConversationScrollRouter(codex: scroll, claude: scroll)
        )
        let anchor = JumpAnchor.application(.codexThread(id: "thread-return"))
        let presence = taskPresence(
            sessionKey: "handoff-return",
            title: "Open and return",
            lastActivityAt: Date(),
            jumpAnchor: anchor
        )

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation
        ))
        observation.emit(AgentMonitorSnapshot(presences: [presence.id: presence]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.count == 1 }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let published = try #require(publisher.lastSnapshot)
        let cardID = try #require(published.taskBoard?.cards.first?.id)
        let taskID = TaskCardInteractionIdentifiers.taskID(for: cardID)

        let detailNavigation = DisplayNavigationState(
            page: .detail, detailTaskID: taskID, viewedSnapshotNumber: published.sequence)
        let scrolling = HostScrollDirective(
            direction: .down,
            target: USBInputReport.Target(taskID: taskID, snapshotNumber: published.sequence))
        transport.emit(.navigationState(detailNavigation), generation: generation)
        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .openHostSession,
            taskID: taskID,
            snapshotSequence: published.sequence
        )), generation: generation)
        try await eventually { jumpPort.openedAnchors == [anchor] }
        #expect(focus.capturedAnchors == [anchor])

        transport.emit(.hostScroll(scrolling), generation: generation)
        // wait-exempt: a quiet period: scroll does not move before the jump completes for 40 ms.
        for _ in 0..<40 where scroll.pixels.isEmpty && scroll.preparations == 0 {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(scroll.pixels.isEmpty)
        #expect(scroll.preparations == 0)
        jumpPort.complete()
        try await eventually { !scroll.pixels.isEmpty }
        if navigationFirst {
            let resets = scroll.resets
            transport.emit(.navigationState(DisplayNavigationState(page: .list)), generation: generation)
            try await eventually { scroll.resets > resets }
            let count = scroll.pixels.count
            // After leaving the detail, the scroll request of the same task has no takeover position and no longer scrolls.
            transport.emit(
                .hostScroll(HostScrollDirective(direction: .up, target: scrolling.target)),
                generation: generation)
            // wait-exempt: a quiet period: scroll does not move after leaving detail for 40 ms.
            for _ in 0..<40 where scroll.pixels.count == count && focus.activatedProcessIdentifiers.isEmpty {
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(scroll.pixels.count == count)
            #expect(focus.activatedProcessIdentifiers.isEmpty)
        }
        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .returnHostSession, taskID: taskID, snapshotSequence: published.sequence
        )), generation: generation)
        try await eventually { focus.activatedProcessIdentifiers == [42] }
        let count = scroll.pixels.count
        // Returning to the local detail does not require a LIST observation.
        // A later DETAIL report must not restore the old host ownership.
        transport.emit(.navigationState(detailNavigation), generation: generation)
        transport.emit(.hostScroll(scrolling), generation: generation)
        // wait-exempt: a quiet period: a later detail report does not resume scrolling for 40 ms.
        for _ in 0..<40 where scroll.pixels.count == count {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(scroll.pixels.count == count)

        // A second explicit right swipe grants ownership only after its jump.
        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .openHostSession, taskID: taskID, snapshotSequence: published.sequence
        )), generation: generation)
        try await eventually { jumpPort.openedAnchors.count == 2 }
        transport.emit(
            .hostScroll(HostScrollDirective(direction: .up, target: scrolling.target)),
            generation: generation)
        // wait-exempt: a quiet period: scroll waits for the second jump to complete for 40 ms.
        for _ in 0..<40 where scroll.pixels.count == count {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(scroll.pixels.count == count)
        jumpPort.complete()
        try await eventually { scroll.pixels.count > count }
        #expect(scroll.pixels.last! < 0)
        await coordinator.stop()
    }

    @Test
    func aDeviceOpenIsAnsweredWithItsOutcomeAndOnlyItsOwnReturnEndsIt() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let jumpPort = SuspendedJumpPortDouble()
        let focus = ExternalApplicationFocusDouble(capturedProcessIdentifier: 42)
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            publisher: publisher,
            taskObservation: observation,
            externalAppFocus: focus,
            jumpPort: jumpPort
        )
        let anchor = JumpAnchor.application(.codexThread(id: "thread-outcome"))
        let presence = taskPresence(
            sessionKey: "handoff-outcome",
            title: "Open outcome",
            lastActivityAt: Date(),
            jumpAnchor: anchor
        )

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation
        ))
        observation.emit(AgentMonitorSnapshot(presences: [presence.id: presence]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.count == 1 }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let published = try #require(publisher.lastSnapshot)
        let taskID = TaskCardInteractionIdentifiers.taskID(for: try #require(published.taskBoard?.cards.first?.id))
        func open(_ operation: UInt32, task: UInt64 = taskID, question: UInt64 = 0) -> ScreenInboundEvent {
            .semanticInteraction(ScreenSemanticInteractionAction(
                kind: .openHostSession, taskID: task, snapshotSequence: published.sequence,
                waitingID: question, operationNumber: operation))
        }

        // Open a task that is not on the dashboard: admission fails, the failure is returned immediately, and no jump happens.
        transport.emit(open(6, task: taskID + 1), generation: generation)
        try await eventually { transport.userActionResults.count == 1 }
        #expect(transport.userActionResults.first == USBUserActionResult(
            kind: .openHostSession, operationNumber: 6, taskID: taskID + 1, outcome: .failed))
        #expect(jumpPort.openedAnchors.isEmpty)

        // The question number disagrees with the card the device sees: an explicit failure is returned and no jump happens.
        transport.emit(open(7, question: 55), generation: generation)
        try await eventually { transport.userActionResults.count == 2 }
        #expect(transport.userActionResults.last == USBUserActionResult(
            kind: .openHostSession, operationNumber: 7, taskID: taskID, outcome: .failed))

        // Regular open: success is returned only after the jump completes.
        transport.emit(open(8), generation: generation)
        try await eventually { jumpPort.openedAnchors == [anchor] }
        // wait-exempt: a quiet period: no open outcome is sent before the jump completes for 30 ms.
        for _ in 0..<30 where transport.userActionResults.count == 2 {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(transport.userActionResults.count == 2)
        jumpPort.complete()
        try await eventually { transport.userActionResults.count == 3 }
        #expect(transport.userActionResults.last == USBUserActionResult(
            kind: .openHostSession, operationNumber: 8, taskID: taskID, outcome: .succeeded))

        // The return of a different open does not end this takeover; only the return of the same open restores the original app, and the return returns no result.
        func returned(_ operation: UInt32) -> ScreenInboundEvent {
            .semanticInteraction(ScreenSemanticInteractionAction(
                kind: .returnHostSession, taskID: taskID, snapshotSequence: published.sequence,
                operationNumber: operation))
        }
        transport.emit(returned(7), generation: generation)
        // wait-exempt: a quiet period: a mismatched return does not restore focus for 30 ms.
        for _ in 0..<30 where focus.activatedProcessIdentifiers.isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(focus.activatedProcessIdentifiers.isEmpty)
        transport.emit(returned(8), generation: generation)
        try await eventually { focus.activatedProcessIdentifiers == [42] }
        #expect(transport.userActionResults.count == 3)

        // Open the Mac input box of a specified question: the question number matches the card the device sees, and it likewise takes over and returns success.
        let cardQuestion = try #require(published.taskBoard?.cards.first?.interaction?.waitingID)
        transport.emit(open(9, question: cardQuestion), generation: generation)
        try await eventually { jumpPort.openedAnchors.count == 2 }
        jumpPort.complete()
        try await eventually { transport.userActionResults.count == 4 }
        #expect(transport.userActionResults.last == USBUserActionResult(
            kind: .openHostSession, operationNumber: 9, taskID: taskID, outcome: .succeeded))
        await coordinator.stop()
    }
    @Test(.bug(id: "screen-waiting-answer-during-layout"))
    func screenWaitingOptionAcceptsCurrentIdentityWithOlderSnapshotSequence() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let responsePort = QuestionResponsePortDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport,
            store: DeviceEndpointStore(),
            publisher: publisher,
            taskObservation: observation,
            responsePort: responsePort
        )
        let original = writableQuestionPresence(sessionKey: "stale-screen-choice")
        let updated = writableQuestionPresence(
            sessionKey: "stale-screen-choice",
            title: "Updated title"
        )

        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready,
            deviceInfo: deviceInfo(),
            bindingGeneration: generation
        ))
        observation.emit(AgentMonitorSnapshot(presences: [original.id: original]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil }
        let oldSnapshot = try #require(publisher.lastSnapshot)
        let oldInteraction = try #require(oldSnapshot.taskBoard?.cards.first?.interaction)

        #expect(oldInteraction.waiting?.metadata == TaskCardWaitingMetadata(
            index: 1, total: 1, canSkip: false, canOpen: false, completingOnMac: false))
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == oldSnapshot.sequence }
        observation.emit(AgentMonitorSnapshot(presences: [updated.id: updated]))
        try await eventually {
            publisher.lastSnapshot?.sequence != oldSnapshot.sequence
                && publisher.lastSnapshot?.taskBoard?.cards.first?.title == "Updated title"
        }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let currentCard = try #require(publisher.lastSnapshot?.taskBoard?.cards.first)
        let currentInteraction = try #require(currentCard.interaction)
        let currentOption = try #require(currentInteraction.options.last)
        #expect(currentInteraction.waitingID == oldInteraction.waitingID)
        #expect(currentInteraction.options.map(\.id) == oldInteraction.options.map(\.id))
        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .submitWaitingOption,
            taskID: TaskCardInteractionIdentifiers.taskID(for: currentCard.id),
            snapshotSequence: oldSnapshot.sequence,
            waitingID: currentInteraction.waitingID,
            optionID: currentOption.id, operationNumber: 1
        )), generation: generation)

        #expect(receivedBeforeRedraw(responsePort.submitted))
        #expect(responsePort.submissions.count == 1)
        let expectedOptionID = try #require(writableQuestionOptionID(for: updated, optionKey: "second"))
        #expect(responsePort.submissions.first?.requestID == updated.inputInbox.nextQuestion?.id)
        #expect(responsePort.submissions.first?.answers.first?.value == .singleChoice(
            optionID: expectedOptionID, freeformText: nil
        ))
        await coordinator.stop()
    }

    @Test(arguments: [false, true])
    func screenWaitingOptionRejectsReplacedQuestionOrOption(replaceQuestion: Bool) async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let responsePort = QuestionResponsePortDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(), publisher: publisher,
            taskObservation: observation, responsePort: responsePort
        )
        let original = writableQuestionPresence(sessionKey: "replaced-screen-choice")
        let updated = writableQuestionPresence(
            sessionKey: "replaced-screen-choice",
            optionLabels: ["Updated first", "Updated second"],
            requestKey: replaceQuestion ? "replacement-question" : nil,
            optionKeys: replaceQuestion ? ["first", "second"] : ["updated-first", "updated-second"]
        )
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation
        ))
        observation.emit(AgentMonitorSnapshot(presences: [original.id: original]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil }
        let oldSnapshot = try #require(publisher.lastSnapshot)
        let oldCard = try #require(oldSnapshot.taskBoard?.cards.first)
        let oldInteraction = try #require(oldCard.interaction)
        let oldOption = try #require(oldInteraction.options.last)

        observation.emit(AgentMonitorSnapshot(presences: [updated.id: updated]))
        try await eventually {
            publisher.lastSnapshot?.sequence != oldSnapshot.sequence
                && publisher.lastSnapshot?.taskBoard?.cards.first?.interaction?.options.last?.label
                    == "Updated second"
        }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let currentSnapshot = try #require(publisher.lastSnapshot)
        let currentCard = try #require(currentSnapshot.taskBoard?.cards.first)
        let currentInteraction = try #require(currentCard.interaction)
        let currentOption = try #require(currentInteraction.options.last)
        #expect(currentCard.id == oldCard.id)
        #expect(currentInteraction.waitingID != oldInteraction.waitingID)
        #expect(currentOption.id != oldOption.id)

        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .submitWaitingOption,
            taskID: TaskCardInteractionIdentifiers.taskID(for: currentCard.id),
            snapshotSequence: currentSnapshot.sequence,
            waitingID: oldInteraction.waitingID,
            optionID: oldOption.id
        )), generation: generation)
        // wait-exempt: a quiet period: replaced question or option produces no submission for 30 ms.
        for _ in 0..<30 where responsePort.submissions.isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(responsePort.submissions.isEmpty)

        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .submitWaitingOption,
            taskID: TaskCardInteractionIdentifiers.taskID(for: currentCard.id),
            snapshotSequence: oldSnapshot.sequence,
            waitingID: currentInteraction.waitingID,
            optionID: currentOption.id
        )), generation: generation)
        try await eventually { responsePort.submissions.count == 1 }
        let expectedOptionID = try #require(writableQuestionOptionID(
            for: updated, optionKey: replaceQuestion ? "second" : "updated-second"
        ))
        #expect(responsePort.submissions.first?.requestID == updated.inputInbox.nextQuestion?.id)
        #expect(responsePort.submissions.first?.answers.first?.value == .singleChoice(
            optionID: expectedOptionID, freeformText: nil
        ))
        await coordinator.stop()
    }

    @Test(.bug(id: "screen-applied-after-recovery"), arguments: [false, true])
    func screenWaitingOptionRequiresAnAppliedBoardOnThisConnection(sameGeneration: Bool) async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let responsePort = QuestionResponsePortDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(), publisher: publisher,
            taskObservation: observation, responsePort: responsePort
        )
        let presence = writableQuestionPresence(sessionKey: "previous-generation-choice")
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let oldGeneration = EndpointBindingGeneration(rawValue: 1)
        let currentGeneration = sameGeneration ? oldGeneration : EndpointBindingGeneration(rawValue: 2)
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: oldGeneration
        ))
        observation.emit(AgentMonitorSnapshot(presences: [presence.id: presence]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil }
        let oldEnvelope = try #require(publisher.lastEnvelope)
        let oldSequence = oldEnvelope.snapshot.sequence
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == oldSequence }
        if sameGeneration {
            transport.emit(ScreenConnectionState(
                phase: .degraded, deviceInfo: deviceInfo(), bindingGeneration: oldGeneration))
            try await eventually { coordinator.snapshot.connectionState.phase == .degraded }
        }
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: currentGeneration
        ))
        try await eventually {
            publisher.lastSnapshot?.sequence != oldSequence
                && publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil
        }
        #expect(coordinator.snapshot.lastAppliedSequence == nil)
        if sameGeneration {
            let oldCard = try #require(oldEnvelope.snapshot.taskBoard?.cards.first)
            let old = try #require(oldCard.interaction)
            transport.emit(.semanticInteraction(.init(
                kind: .submitWaitingOption, taskID: TaskCardInteractionIdentifiers.taskID(for: oldCard.id),
                snapshotSequence: oldSequence, waitingID: old.waitingID, choices: 1, operationNumber: 8)),
                generation: currentGeneration)
            try await eventually { transport.userActionResults.first?.outcome == .failed }
            #expect(responsePort.submissions.isEmpty)
        }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let currentSnapshot = try #require(publisher.lastSnapshot)
        let currentCard = try #require(currentSnapshot.taskBoard?.cards.first)
        let currentInteraction = try #require(currentCard.interaction)
        let currentOption = try #require(currentInteraction.options.last)
        let action = ScreenSemanticInteractionAction(
            kind: .submitWaitingOption,
            taskID: TaskCardInteractionIdentifiers.taskID(for: currentCard.id),
            snapshotSequence: currentSnapshot.sequence,
            waitingID: currentInteraction.waitingID,
            optionID: currentOption.id
        )
        // A delayed commit follows the new board on the same FIFO. The current option must stay actionable.
        publisher.commit(oldEnvelope, snapshotNumber: currentSnapshot.sequence + 1)
        if !sameGeneration { transport.emit(.semanticInteraction(action), generation: oldGeneration) }
        // wait-exempt: a quiet period: previous-generation option submit produces no submission for 30 ms.
        for _ in 0..<30 where responsePort.submissions.isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(responsePort.submissions.isEmpty)
        #expect(coordinator.snapshot.lastAppliedSequence == currentSnapshot.sequence)
        transport.emit(.semanticInteraction(action), generation: currentGeneration)
        try await eventually { responsePort.submissions.count == 1 }
        let expectedOptionID = try #require(writableQuestionOptionID(for: presence, optionKey: "second"))
        #expect(responsePort.submissions.first?.answers.first?.value == .singleChoice(
            optionID: expectedOptionID, freeformText: nil
        ))
        await coordinator.stop()
    }
    @Test
    func deviceBitmapSubmitAnswersThePublishedOptionsAndReportsExplicitFailures() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let responsePort = QuestionResponsePortDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(), publisher: publisher,
            taskObservation: observation, responsePort: responsePort
        )
        let presence = writableQuestionPresence(sessionKey: "bitmap-choice", includesCustom: true)
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation
        ))
        observation.emit(AgentMonitorSnapshot(presences: [presence.id: presence]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let published = try #require(publisher.lastSnapshot)
        let card = try #require(published.taskBoard?.cards.first)
        let interaction = try #require(card.interaction)
        let taskID = TaskCardInteractionIdentifiers.taskID(for: card.id)
        func submit(_ operation: UInt32, choices: UInt8, round: UInt32? = nil) -> ScreenInboundEvent {
            .semanticInteraction(ScreenSemanticInteractionAction(
                kind: .submitWaitingOption, taskID: taskID, snapshotSequence: published.sequence,
                waitingID: interaction.waitingID, choices: choices,
                dictationRound: round, operationNumber: operation))
        }

        // Upstream writeback fails: the whole draft is kept and the device receives result 0.
        responsePort.failNext = true
        transport.emit(submit(3, choices: 0x02), generation: generation)
        try await eventually { transport.userActionResults.count == 1 }
        #expect(transport.userActionResults.last == USBUserActionResult(
            kind: .submitWaitingOption, operationNumber: 3, taskID: taskID, outcome: .failed))

        // Other was chosen but there is no usable dictation round: the device receives result 2 and stays on this question.
        transport.emit(submit(4, choices: 0x04, round: 19), generation: generation)
        try await eventually { transport.userActionResults.count == 2 }
        #expect(transport.userActionResults.last == USBUserActionResult(
            kind: .submitWaitingOption, operationNumber: 4, taskID: taskID, outcome: .staleDictationRound))

        // The second bit of the bitmap corresponds to the second published option; after a successful submit no result is returned.
        transport.emit(submit(5, choices: 0x02), generation: generation)
        try await eventually { responsePort.submissions.count == 2 }
        let expectedOptionID = try #require(writableQuestionOptionID(for: presence, optionKey: "second"))
        #expect(responsePort.submissions.last?.answers.first?.value == .singleChoice(
            optionID: expectedOptionID, freeformText: nil))
        // wait-exempt: a quiet period: a successful submit sends no user action result for 30 ms.
        for _ in 0..<30 where transport.userActionResults.count == 2 {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(transport.userActionResults.count == 2)
        await coordinator.stop()
    }

    @Test(.bug(id: "waiting-handoff-next-question"), arguments: [false, true], [false, true])
    func aNewQuestionCanBeAnsweredBeforeThePreviousHandoffReturns(
        jumpPending: Bool, navigationFirst: Bool
    ) async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let answers = QuestionResponsePortDouble()
        let jump = SuspendedJumpPortDouble()
        let focus = ExternalApplicationFocusDouble(capturedProcessIdentifier: 42)
        let scroll = EndpointScrollDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(), publisher: publisher,
            taskObservation: observation, responsePort: answers, externalAppFocus: focus, jumpPort: jump,
            hostScrollRouter: HostConversationScrollRouter(codex: scroll, claude: EndpointScrollDouble()))
        let generation = EndpointBindingGeneration(rawValue: 1)
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation))

        let anchor = JumpAnchor.application(.codexThread(id: "questions"))
        let first = writableQuestionPresence(sessionKey: "questions", jumpAnchor: anchor)
        observation.emit(AgentMonitorSnapshot(presences: [first.id: first]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil }
        let firstBoard = try #require(publisher.lastSnapshot)
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == firstBoard.sequence }
        let card = try #require(firstBoard.taskBoard?.cards.first)
        let task = TaskCardInteractionIdentifiers.taskID(for: card.id)
        let question = try #require(card.interaction?.waitingID)
        transport.emit(.semanticInteraction(.init(
            kind: .openHostSession, taskID: task, snapshotSequence: firstBoard.sequence,
            waitingID: question, operationNumber: 1)), generation: generation)
        try await eventually { jump.openedAnchors == [anchor] }
        if !jumpPending {
            jump.complete()
            try #require(receivedBeforeRedraw(transport.replied))
            #expect(transport.userActionResults.first?.outcome == .succeeded)
        }

        if navigationFirst {
            // LIST can arrive before the matching Return. A pending jump must
            // still be cancelled if the question changes in that interval.
            transport.emit(.navigationState(.init(page: .list)), generation: generation)
            try await eventually { coordinator.snapshot.navigationState?.page == .list }
        }
        let next = writableQuestionPresence(sessionKey: "questions", jumpAnchor: anchor, requestKey: "next")
        let number = firstBoard.sequence + 100
        // Block the UI from the source update through writeback. The device
        // applies the new question before the first answer can arrive.
        func replaceQuestionDuringLayout() throws {
            defer { jump.complete() }
            observation.emit(AgentMonitorSnapshot(presences: [next.id: next]))
            try #require(publisher.waitForSnapshot { snapshot in
                guard let id = snapshot?.taskBoard?.cards.first?.interaction?.waitingID else { return false }
                return id != question
            })
            let envelope = try #require(publisher.lastEnvelope)
            let interaction = try #require(envelope.snapshot.taskBoard?.cards.first?.interaction)
            let resets = scroll.resets
            let applied = DispatchSemaphore(value: 0)
            let updates = coordinator.makeSnapshotStream()
            let reader = Task.detached {
                for await snapshot in updates where snapshot.lastAppliedSequence == envelope.snapshot.sequence {
                    applied.signal()
                    return
                }
            }
            defer { reader.cancel() }
            publisher.commit(envelope, snapshotNumber: number)
            try #require(receivedBeforeRedraw(applied))
            if !navigationFirst { #expect(scroll.resets > resets) }
            if jumpPending {
                try #require(receivedBeforeRedraw(jump.cancelled))
                jump.complete()
                try #require(receivedBeforeRedraw(transport.replied))
                #expect(transport.userActionResults.first?.outcome == .failed)
            }

            transport.emit(.semanticInteraction(.init(
                kind: .submitWaitingOption, taskID: task, snapshotSequence: firstBoard.sequence,
                waitingID: question, choices: 2, operationNumber: 2)), generation: generation)
            try #require(receivedBeforeRedraw(transport.replied))
            #expect(transport.userActionResults.last == USBUserActionResult(
                kind: .submitWaitingOption, operationNumber: 2, taskID: task, outcome: .failed))
            #expect(answers.submissions.isEmpty)
            transport.emit(.semanticInteraction(.init(
                kind: .submitWaitingOption, taskID: task, snapshotSequence: number,
                waitingID: interaction.waitingID, choices: 1, operationNumber: 3)), generation: generation)
            try #require(receivedBeforeRedraw(answers.submitted))
            #expect(answers.submissions.count == 1)
            #expect(answers.submissions.first?.requestID == next.inputInbox.nextQuestion?.id)
            #expect(transport.userActionResults.count == 2)
        }
        try replaceQuestionDuringLayout()
        if jumpPending {
            #expect(focus.activatedProcessIdentifiers.isEmpty)
            await coordinator.stop()
            return
        }
        transport.emit(.semanticInteraction(.init(
            kind: .returnHostSession, taskID: task, snapshotSequence: number,
            operationNumber: 1)), generation: generation)
        try await eventually { focus.activatedProcessIdentifiers == [42] }
        await coordinator.stop()
    }

    @Test(.bug(id: "waiting-other-after-failed-open"))
    func failedWaitingOpenAllowsInlineOtherButStillBlocksForegroundDictation() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let dictation = ScreenOtherDictationDouble()
        var foregroundStarts = 0
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(), publisher: publisher,
            taskObservation: observation,
            voiceInputHandler: { kind, _ in
                if kind == .pushToTalkPressed { foregroundStarts += 1 }
            },
            screenOtherDictation: dictation, jumpPort: FailedJumpPort()
        )
        let presence = writableQuestionPresence(
            sessionKey: "failed-open-other", includesCustom: true,
            jumpAnchor: .application(.codexThread(id: "failed-open-other")))
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation))
        observation.emit(AgentMonitorSnapshot(presences: [presence.id: presence]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil }
        publisher.commitLatest()
        let published = try #require(publisher.lastSnapshot)
        try await eventually { coordinator.snapshot.lastAppliedSequence == published.sequence }
        let card = try #require(published.taskBoard?.cards.first)
        let taskID = TaskCardInteractionIdentifiers.taskID(for: card.id)
        let interaction = try #require(card.interaction)
        let other = try #require(interaction.options.first { $0.kind == .other })
        transport.emit(.semanticInteraction(.init(
            kind: .openHostSession, taskID: taskID, snapshotSequence: published.sequence,
            waitingID: interaction.waitingID, operationNumber: 1)), generation: generation)
        try await eventually { transport.userActionResults.first?.outcome == .failed }

        // An explicit open failure leaves the question on Screen and has no matching return.
        let target = USBInputReport.Target(taskID: taskID, snapshotNumber: published.sequence)
        transport.emit(.physicalInput(.init(
            kind: .key1Down, sequence: 1, sampleMilliseconds: 100, target: target)), generation: generation)
        transport.emit(.physicalInput(.init(
            kind: .key1Up, sequence: 2, sampleMilliseconds: 200)), generation: generation)
        transport.emit(.physicalInput(.init(
            kind: .key1Down, sequence: 3, sampleMilliseconds: 300, target: target,
            otherCandidate: .init(waitingID: interaction.waitingID, optionID: other.id, round: 3))),
            generation: generation)
        try await eventually { transport.otherDictationResults.first?.status == .captureStarted }
        #expect(dictation.starts == 1)
        #expect(foregroundStarts == 0)
        await coordinator.stop()
    }

    /// Only the reply wait whose own detail was opened on the device is cleared, and only once the read hold has passed,
    /// also when the user has gone back to the list by then.
    @Test(.bug(id: "reply-wait-stale-detail", "An old detail cleared an unseen reply in the same session"))
    func replyWaitOpenedOnTheDeviceIsClearedAfterTheHoldAndNoOtherIs() async throws {
        let screen = try await startReplyWaitScreen()
        let opened = replyWaitPresence(sessionKey: "opened")
        let unopened = replyWaitPresence(sessionKey: "unopened")
        let oldTurn = replyWaitPresence(sessionKey: "same-card")
        let nextTurn = replyWaitPresence(sessionKey: "same-card", turnKey: "next")
        let prior = replyWaitPresence(sessionKey: "replaced")
        let later = replyWaitPresence(sessionKey: "replaced", requestKey: "claude-reply-wait:line-a2#1")
        let noNumber = replyWaitPresence(sessionKey: "missing-number")
        let stale = replyWaitPresence(sessionKey: "stale-number")

        func visit(_ presence: AgentPresence, on number: UInt64) async {
            await screen.open(presence, on: number)
            await screen.leave()
        }

        await screen.show(oldTurn, prior)
        try await screen.apply(71)
        await visit(prior, on: 71)

        // An older detail can arrive after the Mac observes another turn with the same question and request key.
        // A delayed request on the first turn can also arrive during the hold.
        await screen.show(opened, unopened, nextTurn, later, noNumber, stale)
        await visit(oldTurn, on: 71)
        try await screen.apply(72)
        await visit(noNumber, on: 0)
        await visit(stale, on: 71)

        let openedAt = Date()
        await visit(opened, on: 72)
        await screen.waitForReport(of: opened)
        await screen.coordinator.stop()

        let reported = screen.port.seenReplyWaits
        #expect(Set(reported.map { $0.id }) == Set(opened.inputInbox.pendingUserActions.map(\.id)))
        #expect(reported.allSatisfy { $0.at.timeIntervalSince(openedAt) >= SessionListOrderingMemory.readHold })
    }

    /// A reply often reaches its card a few seconds after the user has opened the detail, and the device reports no new
    /// navigation for it.
    @Test(.bug(id: "reply-wait-open-detail", "A reply wait added to the open detail never cleared"))
    func aReplyWaitAppliedToTheOpenDetailIsSeenOneHoldAfterItFirstAppeared() async throws {
        let screen = try await startReplyWaitScreen()
        let repliedAt = Date().addingTimeInterval(-1)
        let quiet = replyWaitPresence(sessionKey: "open", requestKey: nil, repliedAt: repliedAt)
        let asking = replyWaitPresence(sessionKey: "open", repliedAt: repliedAt)
        await screen.show(quiet)
        try await screen.apply(71)
        await screen.open(quiet, on: 71)
        // The visit's own wakes are spent by now, so only the applied wait can schedule the one that reports it.
        try await Task.sleep(for: .seconds(SessionListOrderingMemory.readHold + 0.5))

        await screen.show(asking)
        let appliedAt = Date()
        try await screen.apply(72)
        // The same wait applied again keeps its hold. This sleep is also how late a slow machine may report it.
        try await Task.sleep(for: .seconds(3))
        let appliedAgainAt = Date()
        try await screen.apply(73)
        await screen.waitForReport(of: asking)
        await screen.coordinator.stop()

        let report = try #require(screen.port.seenReplyWaits.first)
        #expect(report.id == asking.inputInbox.pendingUserActions.first?.id)
        #expect(report.at.timeIntervalSince(appliedAt) >= SessionListOrderingMemory.readHold)
        #expect(report.at.timeIntervalSince(appliedAgainAt) < SessionListOrderingMemory.readHold)
    }

    @Test(.bug(id: "reply-wait-open-detail", "A covered reply was seen on the time it had before it was covered"))
    func aReplyWaitCoveredOnTheOpenDetailIsSeenOnlyAHoldAfterItIsShownAgain() async throws {
        let screen = try await startReplyWaitScreen()
        let repliedAt = Date().addingTimeInterval(-1)
        let quiet = replyWaitPresence(sessionKey: "covered", requestKey: nil, repliedAt: repliedAt)
        let asking = replyWaitPresence(sessionKey: "covered", repliedAt: repliedAt)
        let covered = replyWaitPresence(sessionKey: "covered", repliedAt: repliedAt, awaitsPlanApproval: true)
        await screen.show(quiet)
        try await screen.apply(71)
        await screen.open(quiet, on: 71)
        await screen.show(asking)
        try await screen.apply(72)
        try await Task.sleep(for: .seconds(1))
        await screen.show(covered)
        try await screen.apply(73)
        // Past the deadline of the hold the reply had started before it was covered.
        try await Task.sleep(for: .seconds(SessionListOrderingMemory.readHold))

        let shownAgainAt = Date()
        await screen.show(asking)
        try await screen.apply(74)
        await screen.waitForReport(of: asking)
        await screen.coordinator.stop()

        // The first report: one made while the reply was covered would be before it was shown again.
        let report = try #require(screen.port.seenReplyWaits.first)
        #expect(report.id == asking.inputInbox.pendingUserActions.first?.id)
        #expect(report.at.timeIntervalSince(shownAgainAt) >= SessionListOrderingMemory.readHold)
    }

    enum HoldInterruption: CaseIterable { case backToTheList, anotherDetail, reconnected }

    @Test(.bug(id: "reply-wait-open-detail", "A hold started on an open detail needs that detail to stay open"),
          arguments: HoldInterruption.allCases)
    func aReplyWaitAppliedToAnOpenDetailIsNotSeenOnceTheHoldIsCutShort(_ interruption: HoldInterruption) async throws {
        var screen = try await startReplyWaitScreen()
        let quiet = replyWaitPresence(sessionKey: "cut", requestKey: nil)
        let asking = replyWaitPresence(sessionKey: "cut")
        let witness = replyWaitPresence(sessionKey: "witness")
        await screen.show(quiet, witness)
        try await screen.apply(71)
        await screen.open(quiet, on: 71)
        await screen.show(asking, witness)
        try await screen.apply(72)

        var number: UInt64 = 72
        switch interruption {
        case .backToTheList: await screen.leave()
        case .anotherDetail: break
        case .reconnected:
            try await screen.reconnect()
            number = 73
            try await screen.apply(number)
        }
        // This hold starts after the cut one, so its report shows that the cut one's time has passed.
        await screen.open(witness, on: number)
        await screen.waitForReport(of: witness)
        await screen.coordinator.stop()

        #expect(Set(screen.port.seenReplyWaits.map { $0.id }) == Set(witness.inputInbox.pendingUserActions.map(\.id)))
    }

    @Test(.bug(id: "reply-wait-open-detail", "A newer reply must not inherit the older one's hold"),
          arguments: [true, false])
    func aNewerReplyAppliedDuringAHoldIsSeenOnlyAfterItsOwnHold(olderWasThereWhenOpened: Bool) async throws {
        let screen = try await startReplyWaitScreen()
        let quiet = replyWaitPresence(sessionKey: "newer", requestKey: nil)
        let older = replyWaitPresence(sessionKey: "newer")
        let newer = replyWaitPresence(sessionKey: "newer", turnKey: "next")
        let atOpen = olderWasThereWhenOpened ? older : quiet
        await screen.show(atOpen)
        try await screen.apply(71)
        await screen.open(atOpen, on: 71)
        if !olderWasThereWhenOpened {
            await screen.show(older)
            try await screen.apply(72)
        }
        // Far enough into the older hold to tell the two apart.
        try await Task.sleep(for: .seconds(2))

        await screen.show(newer)
        let appliedAt = Date()
        try await screen.apply(73)
        await screen.waitForReport(of: newer)
        await screen.coordinator.stop()

        let reported = screen.port.seenReplyWaits
        #expect(Set(reported.map { $0.id }) == Set(newer.inputInbox.pendingUserActions.map(\.id)))
        #expect(reported.allSatisfy { $0.at.timeIntervalSince(appliedAt) >= SessionListOrderingMemory.readHold })
    }

    /// Only a reply is ended by being seen; a question waits for its answer.
    @Test
    func aQuestionAppliedToTheOpenDetailIsNeverReportedSeen() async throws {
        let screen = try await startReplyWaitScreen()
        let working = taskPresence(sessionKey: "ask", title: "Ask", lastActivityAt: Date())
        let asking = writableQuestionPresence(sessionKey: "ask")
        await screen.show(working)
        try await screen.apply(71)
        await screen.open(working, on: 71)
        await screen.show(asking)
        try await screen.apply(72)
        // A quiet period: past the hold nothing has been reported.
        try await Task.sleep(for: .seconds(SessionListOrderingMemory.readHold + 1))
        await screen.coordinator.stop()

        #expect(screen.port.seenReplyWaits.isEmpty)
    }

    @Test(.bug(id: "reply-wait-open-detail", "The wait was applied before the report of its detail arrived"))
    func aReplyWaitAppliedJustAheadOfItsDetailReportIsSeenAfterTheHold() async throws {
        let screen = try await startReplyWaitScreen()
        let quiet = replyWaitPresence(sessionKey: "ahead", requestKey: nil)
        let asking = replyWaitPresence(sessionKey: "ahead")
        await screen.show(quiet)
        try await screen.apply(71)
        await screen.show(asking)
        try await screen.apply(72)

        let openedAt = Date()
        await screen.open(quiet, on: 71)
        await screen.waitForReport(of: asking)
        await screen.coordinator.stop()

        let report = try #require(screen.port.seenReplyWaits.first)
        #expect(report.id == asking.inputInbox.pendingUserActions.first?.id)
        #expect(report.at.timeIntervalSince(openedAt) >= SessionListOrderingMemory.readHold)
    }

    enum DisplaySleep: CaseIterable { case beforeTheReplyWasApplied, duringTheHold, beforeALateDetailReport }

    /// The device blanks with the Mac's displays and stays on its page, so nothing on it is seen until they wake.
    @Test(.bug(id: "reply-wait-open-detail", "A reply was cleared on a blanked device"),
          arguments: DisplaySleep.allCases)
    func aReplyWaitOnAnOpenDetailIsSeenOnlyAHoldAfterTheDisplaysWake(_ sleep: DisplaySleep) async throws {
        let screen = try await startReplyWaitScreen()
        let quiet = replyWaitPresence(sessionKey: "sleep", requestKey: nil)
        let asking = replyWaitPresence(sessionKey: "sleep")
        await screen.show(quiet)
        try await screen.apply(71)
        if sleep != .beforeALateDetailReport { await screen.open(quiet, on: 71) }
        if sleep == .beforeTheReplyWasApplied { await screen.coordinator.setHostDisplayPower(.asleep) }
        await screen.show(asking)
        try await screen.apply(72)
        if sleep == .duringTheHold { await screen.coordinator.setHostDisplayPower(.asleep) }
        if sleep == .beforeALateDetailReport {
            await screen.coordinator.setHostDisplayPower(.asleep)
            await screen.open(quiet, on: 71)
        }
        // Past the deadline of any hold started before the wake.
        try await Task.sleep(for: .seconds(SessionListOrderingMemory.readHold + 1))

        let wokeAt = Date()
        await screen.coordinator.setHostDisplayPower(.awake)
        await screen.waitForReport(of: asking)
        await screen.coordinator.stop()

        #expect(screen.port.seenReplyWaits.allSatisfy {
            $0.at.timeIntervalSince(wokeAt) >= SessionListOrderingMemory.readHold
        })
    }

    @Test
    func aReplyWaitThereWhenOpenedIsStillSeenAfterLeavingThroughALaterApplyAndADisplaySleep() async throws {
        let screen = try await startReplyWaitScreen()
        let asking = replyWaitPresence(sessionKey: "there")
        let arrival = replyWaitPresence(sessionKey: "arrival")
        await screen.show(asking)
        try await screen.apply(71)
        await screen.open(asking, on: 71)
        await screen.show(asking, arrival)
        try await screen.apply(72)
        await screen.coordinator.setHostDisplayPower(.asleep)
        await screen.coordinator.setHostDisplayPower(.awake)
        await screen.leave()
        await screen.waitForReport(of: asking)
        await screen.coordinator.stop()
    }

    private func startReplyWaitScreen() async throws -> ReplyWaitScreen {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let port = QuestionResponsePortDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(), publisher: publisher,
            taskObservation: observation, responsePort: port)
        let screen = ReplyWaitScreen(transport: transport, observation: observation, publisher: publisher,
                                     port: port, coordinator: coordinator, deviceInfo: deviceInfo())
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        await screen.becomeReady()
        return screen
    }

    @Test(.bug(id: "tutorial-input-dropped-when-snapshot-number-lags-sequence"))
    func practiceBoardInputIsAnsweredOnADeviceSnapshotNumberBehindTheSequence() async throws {
        let transport = EndpointTransportDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(), publisher: publisher)
        coordinator.practice.tutorial = DeviceTutorialCoordinator()
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation))
        try await eventually { publisher.lastSnapshot != nil }
        let cardID = "tutorial-practice"
        let interaction = AgentTaskBoardProjection.hostInteraction(
            cardID: cardID, requestID: "practice", question: "Open this practice task on Mac.")
        coordinator.setTutorialBoard(TaskBoardSnapshot(
            cards: [TaskCardSnapshot(
                id: cardID, providerCode: .codexCLI, title: "Practice", boardState: .input,
                progressText: "", replyText: "", interaction: interaction)],
            selectedCardID: cardID))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.id == cardID }

        // The device numbers its snapshots by transaction. Publications that changed nothing moved the sequence only,
        // so the board is the device's first snapshot while its sequence is higher.
        let sequence = try #require(publisher.lastSnapshot?.sequence)
        let deviceSnapshotNumber: UInt64 = 1
        #expect(deviceSnapshotNumber < sequence)
        publisher.commitLatest(snapshotNumber: deviceSnapshotNumber)
        try await eventually { coordinator.practice.tutorialBoardAcknowledged }

        transport.emit(.semanticInteraction(ScreenSemanticInteractionAction(
            kind: .openHostSession, taskID: TaskCardInteractionIdentifiers.taskID(for: cardID),
            snapshotSequence: deviceSnapshotNumber, waitingID: interaction.waitingID, operationNumber: 1)),
            generation: generation)
        // The practice board answers the device for an action made on the board it is showing.
        try await eventually { transport.userActionResults.count == 1 }
        await coordinator.stop()
    }

    @Test
    func screenOtherRoundConfirmsTheStartAndWritesBackTheFinalText() async throws {
        let transport = EndpointTransportDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let publisher = EndpointProjectionPublisherDouble()
        let dictation = ScreenOtherDictationDouble()
        let coordinator = makeScreenCoordinator(
            transport: transport, store: DeviceEndpointStore(), publisher: publisher,
            taskObservation: observation, screenOtherDictation: dictation
        )
        let presence = writableQuestionPresence(sessionKey: "other-round", includesCustom: true)
        await coordinator.start()
        try await eventually { transport.startCallCount == 1 }
        let generation = EndpointBindingGeneration(rawValue: 1)
        transport.emit(ScreenConnectionState(
            phase: .ready, deviceInfo: deviceInfo(), bindingGeneration: generation
        ))
        observation.emit(AgentMonitorSnapshot(presences: [presence.id: presence]))
        try await eventually { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil }
        publisher.commitLatest()
        try await eventually { coordinator.snapshot.lastAppliedSequence == publisher.lastSnapshot?.sequence }
        let published = try #require(publisher.lastSnapshot)
        let card = try #require(published.taskBoard?.cards.first)
        let interaction = try #require(card.interaction)
        let otherOption = try #require(interaction.options.last)
        #expect(otherOption.kind == .other)
        let candidate = USBInputReport.OtherCandidate(
            waitingID: interaction.waitingID, optionID: otherOption.id, round: 3)

        // The candidate is not on a published question: no round is opened and no result is written.
        await coordinator.beginScreenOtherDictation(USBInputReport.OtherCandidate(
            waitingID: interaction.waitingID &+ 1, optionID: otherOption.id, round: 9))
        // wait-exempt: a quiet period: a rejected candidate opens no round and writes no result for 30 ms.
        for _ in 0..<30 where dictation.starts == 0 && transport.otherDictationResults.isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(dictation.starts == 0)
        #expect(transport.otherDictationResults.isEmpty)

        // The round-open confirmation is written first.
        await coordinator.beginScreenOtherDictation(candidate)
        try await eventually { transport.otherDictationResults.count == 1 }
        #expect(transport.otherDictationResults.first?.status == .captureStarted)
        #expect(dictation.starts == 1)

        // The final state fills back the original text and writes status 1.
        dictation.finish(VoiceSessionCompletion(
            kind: .deliveredToScreen(result: VoiceTranscriptResult(original: "\u{79BB}\u{7EBF}", polished: "\u{79BB}\u{7EBF}")), // "offline" in Chinese
            startedAt: Date(), sessionDuration: 1, audio: nil))
        try await eventually { transport.otherDictationResults.count == 2 }
        #expect(transport.otherDictationResults.last?.status == .finalText)
        #expect(transport.otherDictationResults.last?.text == "\u{79BB}\u{7EBF}") // "offline" in Chinese

        // Cancel after opening a new round: write status 0.
        await coordinator.beginScreenOtherDictation(candidate)
        try await eventually { dictation.starts == 2 }
        dictation.finish(VoiceSessionCompletion(
            kind: .cancelled, startedAt: Date(), sessionDuration: 1, audio: nil))
        try await eventually { transport.otherDictationResults.count == 4 }
        #expect(transport.otherDictationResults.last?.status == .failed)

        // When a recording already exists this press only stops the old recording: the new candidate is not confirmed.
        dictation.nextStart = .stoppedPrevious
        await coordinator.beginScreenOtherDictation(candidate)
        // wait-exempt: a quiet period: stopping the previous recording confirms no new candidate for 30 ms.
        for _ in 0..<30 where transport.otherDictationResults.count == 4 {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(dictation.starts == 3)
        #expect(transport.otherDictationResults.count == 4)
        await coordinator.stop()
    }

    @Test
    func everyInboundEventUsesTheSameGenerationGate() {
        let generation = EndpointBindingGeneration(rawValue: 2)
        let policy = DeviceEndpointPolicy(
            registry: DeviceEndpointRegistry(endpoints: [
                DeviceEndpointStore.primaryScreenEndpointID: DeviceEndpointSnapshot(
                    descriptor: EndpointDescriptor(
                        logicalEndpointID: DeviceEndpointStore.primaryScreenEndpointID,
                        role: .screen
                    ),
                    bindingGeneration: generation,
                    status: .ready
                )
            ]),
            expectedBindingGeneration: generation
        )
        let events: [ScreenInboundEvent] = [
            .navigationState(DisplayNavigationState(page: .list)),
            .physicalInput(physicalInput(.key2Down)),
            .physicalInput(physicalInput(.key2Up)),
            .joystickDirection(ScreenJoystickChange(direction: .up, sampleMilliseconds: 1)),
            .hostScroll(HostScrollDirective(direction: .down, target: nil)),
            .inputStateInvalidated,
            .semanticInteraction(ScreenSemanticInteractionAction(
                kind: .openHostSession, taskID: 1, snapshotSequence: 1
            )),
            .semanticInteraction(ScreenSemanticInteractionAction(
                kind: .submitWaitingOption, taskID: 1, snapshotSequence: 1,
                waitingID: 1, optionID: 1
            )),
        ]

        for event in events {
            #expect(ScreenCoordinator.acceptsInboundObservation(
                ScreenInboundObservation(event: event, bindingGeneration: generation),
                policy: policy
            ))
            #expect(!ScreenCoordinator.acceptsInboundObservation(
                ScreenInboundObservation(
                    event: event,
                    bindingGeneration: EndpointBindingGeneration(rawValue: 1)
                ),
                policy: policy
            ))
        }

        // When the endpoint is disconnected / failed, the whole batch of events is rejected, even if the generation matches.
        for status in [DeviceEndpointStatus.disconnected, .failed] {
            let unavailable = DeviceEndpointPolicy(
                registry: DeviceEndpointRegistry(endpoints: [
                    DeviceEndpointStore.primaryScreenEndpointID: DeviceEndpointSnapshot(
                        descriptor: EndpointDescriptor(
                            logicalEndpointID: DeviceEndpointStore.primaryScreenEndpointID, role: .screen
                        ), bindingGeneration: generation, status: status
                    )
                ]), expectedBindingGeneration: generation
            )
            for event in events {
                #expect(!ScreenCoordinator.acceptsInboundObservation(
                    ScreenInboundObservation(event: event, bindingGeneration: generation),
                    policy: unavailable
                ))
            }
        }
    }

    private func deviceInfo() -> ScreenDeviceInfo {
        ScreenDeviceInfo(
            deviceID: "SlashVibe-P4",
            firmwareVersion: "1.2.3",
            protocolVersion: 4,
            screenWidth: 480,
            screenHeight: 360,
            transportKind: .cdc,
            supportsInputReturn: true,
            supportsSemanticInteraction: true
        )
    }

    private func makeScreenCoordinator(
        transport: any ScreenRuntimeTransport,
        store: DeviceEndpointStore,
        txBatteryHandler: @escaping @Sendable (USBTXBattery, EndpointBindingGeneration) -> Void = { _, _ in },
        publisher: (any DisplayProjectionPort)? = nil,
        taskObservation: (any AgentMonitorSnapshotSource)? = nil,
        responsePort: (any AgentMonitorResponsePort)? = nil,
        physicalControlEventHandler: @escaping @MainActor (PhysicalControlEventKind) -> Void = { _ in },
        newConversationChordHandler: (@MainActor (Bool) -> Void)? = nil,
        undoCurrentInputHandler: @escaping @MainActor () -> Void = {},
        voiceInputHandler: (@MainActor (PhysicalControlEventKind, VoiceTarget) -> Void)? = nil,
        screenOtherDictation: (any ScreenOtherDictationPort)? = nil,
        voiceRoutingPolicy: VoiceRoutingPolicy = .presentedDetail,
        externalAppFocus: (any HostApplicationFocusPort)? = nil,
        jumpPort: (any JumpAnchorExecutionPort)? = nil,
        hostScrollRouter: HostConversationScrollRouter? = nil,
        sleepClock: any SleepClock = ImmediateSleepClock(),
        snapshotRebuildMinimumInterval: TimeInterval = 0.5,
        tokenMetrics: (any TokenMetricsStreamSource)? = nil,
        sessionOrdering: @escaping @Sendable () -> AgentSessionOrdering = { .default }
    ) -> ScreenCoordinator {
        ScreenCoordinator(
            voiceCoordinator: makeTestVoiceCoordinator(
                usageStats: TestUsageStatsStore(),
                sleepClock: ImmediateSleepClock()
            ),
            taskObservation: taskObservation,
            responsePort: responsePort,
            transport: transport,
            projectionPublisher: publisher ?? EndpointProjectionPublisherDouble(),
            endpointStore: store,
            physicalControlEventHandler: physicalControlEventHandler,
            voiceInputHandler: voiceInputHandler,
            screenOtherDictation: screenOtherDictation,
            voiceRoutingPolicy: voiceRoutingPolicy,
            newConversationChordHandler: newConversationChordHandler,
            undoCurrentInputHandler: undoCurrentInputHandler,
            txBatteryHandler: txBatteryHandler,
            tokenMetricsObservation: tokenMetrics,
            sleepClock: sleepClock,
            snapshotRebuildMinimumInterval: snapshotRebuildMinimumInterval,
            externalAppFocus: externalAppFocus,
            jumpPort: jumpPort,
            hostScrollRouter: hostScrollRouter,
            sessionOrdering: sessionOrdering
        )
    }

    private func physicalInput(
        _ kind: ScreenPhysicalInputKind,
        sequence: UInt8 = 1,
        sampleMilliseconds: UInt32 = 1
    ) -> ScreenInputEvent {
        ScreenInputEvent(kind: kind, sequence: sequence, sampleMilliseconds: sampleMilliseconds)
    }

    private func taskPresence(
        sessionKey: String,
        title: String,
        lastActivityAt: Date,
        jumpAnchor: JumpAnchor? = nil
    ) -> AgentPresence {
        let sessionID = SessionID(product: .codex, productSessionID: sessionKey)
        let turnID = TurnID(sessionID: sessionID, turnKey: "turn-\(sessionKey)")
        let turn = Turn(
            id: turnID,
            startedAt: lastActivityAt.addingTimeInterval(-30),
            taskPrompt: title,
            state: .working(lastActivityAt: lastActivityAt)
        )
        return AgentPresence(
            session: SessionDescriptor(id: sessionID, title: title),
            turns: [turnID: turn],
            jumpAnchor: jumpAnchor
        )
    }

    private func endedPresence(sessionKey: String, title: String, state: TurnState) -> AgentPresence {
        let sessionID = SessionID(product: .codex, productSessionID: sessionKey)
        let turnID = TurnID(sessionID: sessionID, turnKey: "turn-\(sessionKey)")
        let turn = Turn(id: turnID, startedAt: Date().addingTimeInterval(-120), taskPrompt: title, state: state)
        return AgentPresence(session: SessionDescriptor(id: sessionID, title: title), turns: [turnID: turn])
    }

    /// A completed turn that waits for the user's reply; with no `requestKey`, one that has not asked (yet).
    /// `awaitsPlanApproval` adds the plan approval a completed turn keeps, which the card shows instead of the reply.
    private func replyWaitPresence(sessionKey: String, turnKey: String = "turn", requestKey: String? = "claude-reply-wait:line-a1#1",
                                   repliedAt: Date = Date().addingTimeInterval(-1),
                                   awaitsPlanApproval: Bool = false) -> AgentPresence {
        let sessionID = SessionID(product: .claudeCode, productSessionID: sessionKey)
        let turnID = TurnID(sessionID: sessionID, turnKey: turnKey)
        let requests = requestKey.map { key in
            UserActionRequest(
                id: UserInputID(turnID: turnID, kind: .userAction, requestKey: key),
                requestedAt: repliedAt, server: "Claude", responseCapability: .sourceOnly,
                prompt: UserActionPrompt(message: "Which database?", destination: .mainWindow))
        }
        var activities = requests.map { [TurnActivity.userInput(UserInputActivity(request: .userAction($0)))] } ?? []
        if awaitsPlanApproval {
            let plan = PlanApprovalRequest(
                id: UserInputID(turnID: turnID, kind: .planApproval, requestKey: "plan"),
                requestedAt: repliedAt, anchor: .assistantMessage(key: "plan"), responseCapability: .sourceOnly,
                prompt: PlanApprovalPrompt(plan: "Set up storage."), responseOptions: [])
            activities.append(.userInput(UserInputActivity(request: .planApproval(plan))))
        }
        let turn = Turn(
            id: turnID, startedAt: repliedAt.addingTimeInterval(-30), taskPrompt: sessionKey,
            activityLog: TurnActivityLog(turnID: turnID, activities: activities),
            state: .completed(TurnCompletion(endedAt: repliedAt)))
        return AgentPresence(session: SessionDescriptor(id: sessionID, title: sessionKey), turns: [turnID: turn])
    }

    func writableQuestionPresence(
        sessionKey: String,
        title: String = "Question",
        optionLabels: [String] = ["First", "Second"],
        blocking: Bool = true,
        includesCustom: Bool = false,
        jumpAnchor: JumpAnchor? = nil,
        requestKey: String? = nil,
        optionKeys: [String] = ["first", "second"]
    ) -> AgentPresence {
        precondition(optionLabels.count == 2)
        precondition(optionKeys.count == 2)
        let sessionID = SessionID(product: .codex, productSessionID: sessionKey)
        let turnID = TurnID(sessionID: sessionID, turnKey: "turn-\(sessionKey)")
        let requestID = UserInputID(turnID: turnID, kind: .question, requestKey: requestKey ?? "question-\(sessionKey)")
        let questionID = QuestionID(requestID: requestID, questionKey: "choice")
        let question = QuestionItem(
            id: questionID,
            text: "Choose one",
            answerMode: .singleChoice(options: [
                QuestionOption(
                    id: QuestionOptionID(questionID: questionID, optionKey: optionKeys[0]),
                    label: optionLabels[0]
                ),
                QuestionOption(
                    id: QuestionOptionID(questionID: questionID, optionKey: optionKeys[1]),
                    label: optionLabels[1]
                ),
            ] + (includesCustom ? [QuestionOption(
                id: QuestionOptionID(questionID: questionID, optionKey: "custom"),
                label: "Other", allowsFreeform: true
            )] : []))
        )
        let request = QuestionRequest(
            id: requestID,
            requestedAt: Date(timeIntervalSince1970: 100),
            anchor: blocking ? .toolActivity(key: requestID.requestKey) : .assistantMessage(key: requestID.requestKey),
            responseCapability: .writeBack,
            prompt: QuestionPrompt(questions: [question])
        )
        return AgentPresence(
            session: SessionDescriptor(id: sessionID, title: title),
            turns: [turnID: Turn(
                id: turnID,
                startedAt: Date(timeIntervalSince1970: 100),
                taskPrompt: "Question",
                activityLog: TurnActivityLog(
                    turnID: turnID,
                    activities: [.userInput(UserInputActivity(request: .question(request)))]
                ),
                state: .working(lastActivityAt: Date(timeIntervalSince1970: 100))
            )],
            jumpAnchor: jumpAnchor
        )
    }

    private func writableQuestionOptionID(
        for presence: AgentPresence,
        questionKey: String = "choice",
        optionKey: String
    ) -> QuestionOptionID? {
        guard let request = presence.inputInbox.nextQuestion,
              let question = request.prompt.questions.first(where: {
                  $0.id.questionKey == questionKey
              }) else { return nil }
        return QuestionOptionID(questionID: question.id, optionKey: optionKey)
    }

    private func eventually(
        sourceLocation: SourceLocation = #_sourceLocation,
        condition: @escaping @MainActor () async -> Bool
    ) async throws {
        await eventuallyHolds(sourceLocation: sourceLocation) {
            await condition()
        }
    }
}

private final class QuestionResponsePortDouble: AgentMonitorResponsePort, @unchecked Sendable {
    private let lock = NSLock()
    let submitted = DispatchSemaphore(value: 0)
    private var storedSubmissions: [QuestionSubmission] = []
    private var storedApprovals: [ApprovalSubmission] = []

    var submissions: [QuestionSubmission] { lock.withLock { storedSubmissions } }
    private var storedSeenReplyWaits: [(id: UserInputID, at: Date)] = []
    var seenReplyWaits: [(id: UserInputID, at: Date)] { lock.withLock { storedSeenReplyWaits } }
    /// The next commit throws after being recorded, simulating an upstream writeback failure.
    var failNext = false

    func submit(_ submission: QuestionSubmission) async throws {
        let shouldFail = lock.withLock {
            storedSubmissions.append(submission)
            defer { failNext = false }
            return failNext
        }
        submitted.signal()
        if shouldFail { throw QuestionResponseFailure.unavailable }
    }

    func submit(_ submission: ApprovalSubmission) async throws {
        lock.withLock { storedApprovals.append(submission) }
    }

    func resolveSeenReplyWait(_ requestID: UserInputID) async {
        lock.withLock { storedSeenReplyWaits.append((requestID, Date())) }
    }
}

private enum QuestionResponseFailure: Error {
    case unavailable
}

/// A ready Screen whose device applies a board and opens or leaves a detail only when told to.
@MainActor
private struct ReplyWaitScreen {
    let transport: EndpointTransportDouble
    let observation: AgentMonitorSnapshotObservationDouble
    let publisher: EndpointProjectionPublisherDouble
    let port: QuestionResponsePortDouble
    let coordinator: ScreenCoordinator
    let deviceInfo: ScreenDeviceInfo
    private var generation = EndpointBindingGeneration(rawValue: 1)

    init(transport: EndpointTransportDouble, observation: AgentMonitorSnapshotObservationDouble,
         publisher: EndpointProjectionPublisherDouble, port: QuestionResponsePortDouble,
         coordinator: ScreenCoordinator, deviceInfo: ScreenDeviceInfo) {
        self.transport = transport
        self.observation = observation
        self.publisher = publisher
        self.port = port
        self.coordinator = coordinator
        self.deviceInfo = deviceInfo
    }

    func becomeReady() async {
        transport.emit(ScreenConnectionState(phase: .ready, deviceInfo: deviceInfo, bindingGeneration: generation))
        await eventuallyHolds("the Screen is connected") { [coordinator, generation] in
            coordinator.snapshot.connectionState.phase == .ready
                && coordinator.snapshot.connectionState.bindingGeneration == generation
        }
    }

    /// Returns once a board for the new connection is published; the device has not applied it yet.
    mutating func reconnect() async throws {
        transport.emit(ScreenConnectionState(phase: .disconnected, bindingGeneration: generation))
        await eventuallyHolds("the Screen is disconnected") { [coordinator] in
            coordinator.snapshot.connectionState.phase == .disconnected
        }
        generation = generation.advanced()
        await becomeReady()
        await eventuallyHolds("a board is published on the new connection") { [publisher, generation] in
            publisher.lastEnvelope?.bindingGeneration == generation
        }
    }

    /// The monitor reports these sessions, and the Screen publishes a board that differs for it.
    func show(_ presences: AgentPresence...) async {
        let before = publisher.interactionsByCardID
        observation.emit(AgentMonitorSnapshot(presences: Dictionary(uniqueKeysWithValues: presences.map { ($0.id, $0) })))
        await eventuallyHolds("the board shows the sessions") { [publisher] in
            publisher.interactionsByCardID != before
        }
    }

    func apply(_ number: UInt64) async throws {
        let envelope = try #require(publisher.lastEnvelope)
        publisher.commit(envelope, snapshotNumber: number)
        await eventuallyHolds("the Screen has the applied board") { [coordinator] in
            coordinator.snapshot.lastAppliedSequence == envelope.snapshot.sequence
        }
    }

    func open(_ presence: AgentPresence, on number: UInt64) async {
        let taskID = TaskCardInteractionIdentifiers.taskID(for: AgentTaskBoardProjection.cardID(for: presence.id))
        transport.emit(.navigationState(.init(page: .detail, detailTaskID: taskID, viewedSnapshotNumber: number)),
                       generation: generation)
        await eventuallyHolds("the detail is open") { [coordinator] in
            coordinator.snapshot.navigationState?.detailTaskID == taskID
        }
    }

    func leave() async {
        transport.emit(.navigationState(.init(page: .list)), generation: generation)
        await eventuallyHolds("the list is open") { [coordinator] in
            coordinator.snapshot.navigationState?.page == .list
        }
    }

    func waitForReport(of presence: AgentPresence) async {
        let sessionID = presence.id
        await eventuallyHolds("the reply wait is reported as seen", timeout: .seconds(15)) { [port] in
            port.seenReplyWaits.contains { $0.id.sessionID == sessionID }
        }
    }
}

private final class ScreenOtherDictationDouble: ScreenOtherDictationPort {
    private struct State {
        var starts = 0
        var nextStart: ScreenOtherStart = .started(UUID())
        var completion: (@Sendable (VoiceSessionCompletion) -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var starts: Int { state.withLock { $0.starts } }
    var nextStart: ScreenOtherStart {
        get { state.withLock { $0.nextStart } }
        set { state.withLock { $0.nextStart = newValue } }
    }

    func beginScreenOtherDictation(
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> ScreenOtherStart {
        state.withLock { state in
            state.starts += 1
            let result = state.nextStart
            state.nextStart = .started(UUID())
            if case .started = result { state.completion = completion }
            return result
        }
    }

    func finish(_ completion: VoiceSessionCompletion) {
        let callback = state.withLock { $0.completion }
        callback?(completion)
    }
}

private final class EndpointTransportDouble: ScreenRuntimeTransport, @unchecked Sendable {
    var inboundEvents: AsyncStream<ScreenInboundObservation> {
        lock.withLock { inboundFanout.subscribeLocked(replay: [], bufferingPolicy: .bufferingNewest(256)) }
    }
    /// A ready report can arrive between start and subscription on any activation.
    /// Replay that report once without carrying the previous connection across stop.
    var connectionStates: AsyncStream<ScreenConnectionState> {
        lock.withLock {
            hasConnectionSubscriber = true
            let replay = stateAwaitingFirstSubscriber.map { [$0] } ?? []
            stateAwaitingFirstSubscriber = nil
            return connectionFanout.subscribeLocked(replay: replay, bufferingPolicy: .bufferingNewest(32))
        }
    }
    let supportsFragmentation = true
    let supportsBidirectionalEvents = true

    var startCallCount: Int { lock.withLock { storedStartCallCount } }
    var stopCallCount: Int { lock.withLock { storedStopCallCount } }
    var currentDeviceInfo: ScreenDeviceInfo? { lock.withLock { storedCurrentDeviceInfo } }
    var currentGeneration: EndpointBindingGeneration? { lock.withLock { storedCurrentGeneration } }
    var userActionResults: [USBUserActionResult] { lock.withLock { storedUserActionResults } }
    var otherDictationResults: [USBOtherDictationResult] { lock.withLock { storedOtherDictationResults } }

    private lazy var connectionFanout = StreamFanout<ScreenConnectionState>(lock: lock)
    private lazy var inboundFanout = StreamFanout<ScreenInboundObservation>(lock: lock)
    private let lock = NSLock()
    private var storedStartCallCount = 0
    private var storedStopCallCount = 0
    private var storedCurrentDeviceInfo: ScreenDeviceInfo?
    private var storedCurrentGeneration: EndpointBindingGeneration?
    let replied = DispatchSemaphore(value: 0)
    private var storedUserActionResults: [USBUserActionResult] = []
    private var storedOtherDictationResults: [USBOtherDictationResult] = []
    private var queuedInbound: [ScreenInboundObservation] = []
    /// The latest state `emit(_:)` received before the first subscription to `connectionStates`.
    private var stateAwaitingFirstSubscriber: ScreenConnectionState?
    private var hasConnectionSubscriber = false

    func start() async {
        lock.withLock { storedStartCallCount += 1 }
        lock.withLock { connectionFanout.publishLocked(ScreenConnectionState(phase: .discovering)) }
    }

    func stop() async {
        lock.withLock {
            storedStopCallCount += 1
            hasConnectionSubscriber = false
        }
    }

    func sendInputCommand(_ input: ScreenInputEventKind) async throws {}
    func sendUserActionResult(
        _ result: USBUserActionResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {
        lock.withLock { storedUserActionResults.append(result) }
        replied.signal()
    }

    func sendOtherDictationResult(
        _ result: USBOtherDictationResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {
        lock.withLock { storedOtherDictationResults.append(result) }
    }

    func emit(_ state: ScreenConnectionState) {
        lock.withLock {
            if let generation = state.bindingGeneration,
               storedCurrentGeneration == nil || generation >= storedCurrentGeneration! {
                storedCurrentGeneration = generation
                storedCurrentDeviceInfo = state.deviceInfo ?? storedCurrentDeviceInfo
            }
        }
        lock.withLock {
            if !hasConnectionSubscriber { stateAwaitingFirstSubscriber = state }
            connectionFanout.publishLocked(state)
        }
    }

    func emit(
        _ event: ScreenInboundEvent,
        generation: EndpointBindingGeneration
    ) {
        lock.withLock { inboundFanout.publishLocked(ScreenInboundObservation(
            event: event, bindingGeneration: generation
        )) }
    }

    func queueInbound(
        _ event: ScreenInboundEvent,
        generation: EndpointBindingGeneration
    ) {
        lock.withLock {
            queuedInbound.append(ScreenInboundObservation(
                event: event,
                bindingGeneration: generation
            ))
        }
    }

    func flushQueuedInbound() {
        let observations = lock.withLock {
            let observations = queuedInbound
            queuedInbound.removeAll()
            return observations
        }
        lock.withLock { observations.forEach { inboundFanout.publishLocked($0) } }
    }
}

private struct FailedJumpPort: JumpAnchorExecutionPort {
    func open(_ anchor: JumpAnchor) async throws(JumpAnchorExecutionError) {
        throw .executionFailed
    }
}

private final class SuspendedJumpPortDouble: JumpAnchorExecutionPort, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let cancelled = DispatchSemaphore(value: 0)
    var openedAnchors: [JumpAnchor] { lock.withLock { storedAnchors } }

    private let lock = NSLock()
    private var storedAnchors: [JumpAnchor] = []
    private var continuation: CheckedContinuation<Void, Never>?

    func open(_ anchor: JumpAnchor) async throws(JumpAnchorExecutionError) {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    self.continuation = continuation
                    storedAnchors.append(anchor)
                }
                entered.signal()
            }
        } onCancel: { self.cancelled.signal() }
        guard !Task.isCancelled else { throw .executionFailed }
    }

    func complete() {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

private final class ExternalApplicationFocusDouble: HostApplicationFocusPort {
    nonisolated let restored = DispatchSemaphore(value: 0)
    private nonisolated let captured = OSAllocatedUnfairLock(initialState: [JumpAnchor]())
    private nonisolated let activated = OSAllocatedUnfairLock(initialState: [pid_t]())
    let capturedProcessIdentifier: pid_t?
    nonisolated var capturedAnchors: [JumpAnchor] { captured.withLock { $0 } }
    nonisolated var activatedProcessIdentifiers: [pid_t] { activated.withLock { $0 } }

    nonisolated init(capturedProcessIdentifier: pid_t?) {
        self.capturedProcessIdentifier = capturedProcessIdentifier
    }

    func captureExternalProcessIdentifier(beforeOpening anchor: JumpAnchor) throws(HostApplicationFocusError) -> pid_t {
        captured.withLock { $0.append(anchor) }
        guard let capturedProcessIdentifier else { throw .applicationUnavailable }
        return capturedProcessIdentifier
    }

    func activate(processIdentifier: pid_t) throws(HostApplicationFocusError) {
        activated.withLock { $0.append(processIdentifier) }
        restored.signal()
    }
}

final class AgentMonitorSnapshotObservationDouble: AgentMonitorSnapshotSource {
    private let session = OSAllocatedUnfairLock(initialState: AsyncStreamFanout<AgentMonitorSnapshot>(retainsLatest: true))

    func makeSnapshotStream() async -> AsyncStream<AgentMonitorSnapshot> {
        session.withLock { $0 }.subscribe(.bufferingNewest(1))
    }

    func beginNewSession() {
        session.withLock { $0 = AsyncStreamFanout(retainsLatest: true) }
    }

    func emit(_ snapshot: AgentMonitorSnapshot) { session.withLock { $0 }.yield(snapshot) }
}

/// Records the published content; tests use `commitLatest` to let the device acknowledge the most recently published content.
final class EndpointProjectionPublisherDouble: DisplayProjectionPort, @unchecked Sendable {
    private let lock = NSLock()
    private let commitContinuation: AsyncStream<DisplayProjectionCommit>.Continuation
    private var storedEnvelopes: [DisplayProjectionEnvelope] = []
    private let published = DispatchSemaphore(value: 0)

    func sentRecordingWhilePresentationWasBusy() -> Bool {
        waitForSnapshot { $0?.waveform?.recordingState == "recording" }
    }

    func sentWhilePresentationWasBusy(after sequence: UInt64) -> Bool {
        waitForSnapshot { ($0?.sequence ?? 0) > sequence }
    }

    fileprivate func waitForSnapshot(_ condition: (DisplaySnapshot?) -> Bool) -> Bool {
        let deadline = DispatchTime.now() + 2
        while !condition(lastSnapshot) {
            guard published.wait(timeout: deadline) == .success else { return false }
        }
        return true
    }

    let commits: AsyncStream<DisplayProjectionCommit>

    init() {
        (commits, commitContinuation) = AsyncStream.makeStream(of: DisplayProjectionCommit.self)
    }

    var envelopes: [DisplayProjectionEnvelope] { lock.withLock { storedEnvelopes } }
    var publishCallCount: Int { envelopes.count }
    var lastEnvelope: DisplayProjectionEnvelope? { envelopes.last }
    var lastSnapshot: DisplaySnapshot? { lastEnvelope?.snapshot }
    var interactionsByCardID: [String: TaskCardInteractionSnapshot?] {
        Dictionary(uniqueKeysWithValues: (lastSnapshot?.taskBoard?.cards ?? []).map { ($0.id, $0.interaction) })
    }

    func publish(_ envelope: DisplayProjectionEnvelope) async -> DisplayProjectionReceipt {
        lock.withLock {
            storedEnvelopes.append(envelope)
            published.signal()
            return .submitted
        }
    }

    /// `snapshotNumber` is the number the device echoes back. It equals the sequence unless the link coalesced
    /// publications or rebuilt one that changed nothing.
    func commitLatest(snapshotNumber: UInt64? = nil) {
        guard let envelope = envelopes.last else { return }
        commit(envelope, snapshotNumber: snapshotNumber)
    }

    func commit(_ envelope: DisplayProjectionEnvelope, snapshotNumber: UInt64? = nil) {
        commitContinuation.yield(.applied(
            binding: envelope.bindingGeneration, snapshotNumber: snapshotNumber ?? envelope.snapshot.sequence, snapshot: envelope.snapshot))
    }
}

/// A diagnostic source with no input queue and no plugin input: it reports nothing, and requests leave no trace either.
private final class NoInputDiagnostics: ScreenInputDiagnosticsPort, DevicePluginInputSource,
    @unchecked Sendable {
    let inputDiagnostics = AsyncStream<ScreenDebugInputDiagnosticsObservation>.makeStream().stream
    let pluginInputEvents = AsyncStream<DevicePluginDisplayInputEvent>.makeStream().stream

    func requestInputDiagnostics() async throws {}
}

/// A stand-in for the simulated device endpoint: records the generation handed out by the arbiter, and uplink events are fed in by the test by generation.
private final class SimulatedEndpointStub: SimulatedEndpointLifecycle, @unchecked Sendable {
    private let lock = NSLock()
    private var storedGeneration: EndpointBindingGeneration?
    private let inbound = AsyncStream<ScreenInboundObservation>.makeStream()
    private let commitSource = AsyncStream<DisplayProjectionCommit>.makeStream()
    private let diagnostics = AsyncStream<ScreenDebugInputDiagnosticsObservation>.makeStream()
    private let pluginInput = AsyncStream<DevicePluginDisplayInputEvent>.makeStream()
    private let connectionHub = AsyncStreamFanout<ScreenConnectionState>()

    var bindingGeneration: EndpointBindingGeneration? { lock.withLock { storedGeneration } }
    var inboundEvents: AsyncStream<ScreenInboundObservation> { inbound.stream }
    var connectionStates: AsyncStream<ScreenConnectionState> {
        connectionHub.subscribe(.bufferingNewest(1))
    }
    var commits: AsyncStream<DisplayProjectionCommit> { commitSource.stream }
    var inputDiagnostics: AsyncStream<ScreenDebugInputDiagnosticsObservation> { diagnostics.stream }
    var pluginInputEvents: AsyncStream<DevicePluginDisplayInputEvent> { pluginInput.stream }
    let deviceInfo = ScreenDeviceInfo(
        deviceID: "SlashVibe-Simulator", firmwareVersion: "mirror", taskCapacity: 32, transportKind: .loopback,
        supportsInputReturn: true, supportsSemanticInteraction: true)
    let supportsFragmentation = false
    let supportsBidirectionalEvents = true

    func activate(bindingGeneration: EndpointBindingGeneration) async {
        lock.withLock { storedGeneration = bindingGeneration }
    }

    func deactivate() async {
        lock.withLock { storedGeneration = nil }
    }

    func emit(_ event: ScreenInboundEvent, generation: EndpointBindingGeneration) {
        inbound.continuation.yield(ScreenInboundObservation(event: event, bindingGeneration: generation))
    }

    func start() async {}
    func stop() async {}
    func sendInputCommand(_ input: ScreenInputEventKind) async throws {}
    func requestInputDiagnostics() async throws {}
    func sendUserActionResult(
        _ result: USBUserActionResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {}
    func sendOtherDictationResult(
        _ result: USBOtherDictationResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {}
    func publish(_ envelope: DisplayProjectionEnvelope) async -> DisplayProjectionReceipt { .submitted }
}

private final class EndpointScrollDouble: HostConversationScrollPort {
    private nonisolated let record = OSAllocatedUnfairLock(initialState: (preparations: 0, pixels: [Int](), resets: 0))
    nonisolated let moved = DispatchSemaphore(value: 0)
    nonisolated var preparations: Int { record.withLock { $0.preparations } }
    nonisolated var pixels: [Int] { record.withLock { $0.pixels } }
    nonisolated var resets: Int { record.withLock { $0.resets } }

    nonisolated init() {}

    func prepare(for anchor: JumpAnchor) throws(HostConversationScrollError) {
        record.withLock { $0.preparations += 1 }
    }

    func scroll(pixels: Int, stillCurrent: () -> Bool) throws(HostConversationScrollError) {
        guard stillCurrent() else { return }
        record.withLock { $0.pixels.append(pixels) }
        moved.signal()
    }
    func clearTarget() {}
    func resetTarget() {
        record.withLock { $0.resets += 1 }
    }
}

