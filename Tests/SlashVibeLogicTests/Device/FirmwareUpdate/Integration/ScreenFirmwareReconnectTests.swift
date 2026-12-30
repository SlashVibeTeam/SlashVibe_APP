import CryptoKit
import Foundation
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure
import Testing

/// An update is sent and the Screen comes back on a new connection, with nobody relaunching the app.
/// The endpoint, the registry, both firmware coordinators and the journals are real; the runtime, the inspection, the
/// transfer and the controller and receiver queries are doubles.
@MainActor
@Suite
struct ScreenFirmwareReconnectTests {
    enum Comeback: String, CaseIterable, Sendable {
        case sameRuntime, restartedRuntime, afterTheSimulatedDevice
    }

    @Test(.bug(id: "update-unconfirmed-until-relaunch",
               "after the Screen came back on a new connection the update stayed unconfirmed until the app was relaunched"),
          arguments: Comeback.allCases)
    func anUpdateIsConfirmedOnTheScreensNewConnection(comeback: Comeback) async throws {
        try await withBench { bench in
            try await bench.connect(3, runningNewImage: false)
            // The check of this connection holds the coordinator, which refuses an install meanwhile.
            await bench.checkFinished()
            bench.reboot.comeBack = { try await bench.comeBack(comeback) }

            _ = try await bench.coordinator.installAndActivate(image: reconnectArtifact())

            // The update session left the connection numbered two higher than the one it was opened on.
            #expect(bench.reboot.restarted == [.init(rawValue: 5)])
            #expect(try await bench.journal.load() == nil)
            #expect(await bench.coordinator.snapshot() == .idle)
        }
    }

    @Test(.bug(id: "restart-hits-replacement-screen",
               "a restart bound to the connection read before the update session would be refused after it"),
          arguments: [false, true])
    func theRestartAfterTheCommitReachesTheConnectionTheUpdateSessionLeftBehind(
        afterTheSimulatedDevice: Bool
    ) async throws {
        try await withBench { bench in
            try await bench.connect(1, runningNewImage: true)
            if afterTheSimulatedDevice { try await bench.passThroughTheSimulatedDevice() }
            try await bench.connect(2, runningNewImage: false)
            await bench.checkFinished()

            // The Screen never boots the new image.
            await #expect(throws: (any Error).self) {
                try await bench.coordinator.installAndActivate(image: reconnectArtifact())
            }

            // The restart that follows the commit, which the budget does not count, and the budget's two.
            #expect(bench.reboot.restarted == Array(repeating: .init(rawValue: 4), count: 3))
            #expect(bench.reboot.refused == [])
        }
    }

    @Test(.bug(id: "restart-hits-replacement-screen",
               "a Screen that connected while the restart was on its way was restarted in place of the one read"),
          arguments: [false, true])
    func aScreenThatConnectsWhileTheRestartIsOnItsWayIsNotRestarted(afterTheSimulatedDevice: Bool) async throws {
        try await withBench { bench in
            try await bench.connect(1, runningNewImage: true)
            await bench.checkFinished()
            // The endpoint's numbers then differ from the runtime's.
            if afterTheSimulatedDevice { try await bench.passThroughTheSimulatedDevice() }
            _ = try await bench.journal.reserve(reconnectRecord())
            // Voice and the read are past; the replacement, still settling, takes over before the runtime gets the restart.
            bench.reboot.beforeAccepting = {
                bench.reboot.beforeAccepting = nil
                await bench.screen.verifyingItself(reads: .max)
                try await bench.connect(3, runningNewImage: false)
            }

            try await bench.connect(2, runningNewImage: false)
            // The replacement is bound by then, so the check waited for next covers its own.
            await eventuallyHolds("the restart reaches the runtime") {
                await bench.reboot.count + bench.reboot.refused.count > 0
            }
            await bench.checkFinished()

            #expect(bench.reboot.refused == [.init(rawValue: 2)])
            #expect(bench.reboot.restarted == [])
            #expect(await bench.screen.reads.contains(.init(rawValue: 3)))

            await bench.screen.verifyingItself(reads: 0)
            for generation in UInt64(4)...5 {
                try await bench.connect(generation, runningNewImage: false)
                await bench.checkFinished()
            }

            // The refused restart cost nothing: both of the budget are still sent.
            #expect(bench.reboot.restarted == [.init(rawValue: 4), .init(rawValue: 4)])
        }
    }

    @Test(.bug(id: "pending-update-answered-by-another-screen",
               "a Screen connected in place of the updated one was restarted, or its version ended the other one's record"),
          arguments: ScreenImage.allCases, [otherScreenIdentity, nil] as [String?])
    func anUpdateWaitsForItsOwnScreen(replacementRuns: ScreenImage, replacement: String?) async throws {
        try await withBench { bench in
            _ = try await bench.journal.reserve(reconnectRecord())
            bench.attached = replacement
            for generation in UInt64(1)...2 {
                try await bench.connect(generation, running: replacementRuns)
                await bench.checkFinished()
            }

            #expect(bench.reboot.restarted == [])
            #expect(bench.reboot.refused == [])
            #expect(try await bench.journal.load() == reconnectRecord())
            #expect(await bench.workflow.snapshot().failure?.keepsUnattributedRecord == true)

            bench.attached = testScreenIdentity
            bench.reboot.comeBack = { try await bench.comeBack(.sameRuntime) }
            try await bench.connect(3, running: .awaitingRestart)

            await eventuallyHolds { await !bench.hasPendingUpdate() }
            await bench.checkFinished()
            #expect(bench.reboot.restarted == [.init(rawValue: 3)])
            #expect(await bench.workflow.snapshot().phase == .idle)
        }
    }

    @Test(.bug(id: "pending-update-answered-by-another-screen",
               "a Screen swapped in right after the image was written got the restart meant for the updated one"),
          arguments: ScreenImage.allCases)
    func aScreenSwappedInAfterTheCommitIsNeitherRestartedNorTakenForTheUpdatedOne(
        replacementRuns: ScreenImage
    ) async throws {
        try await withBench { bench in
            try await bench.connect(1, runningNewImage: false)
            await bench.checkFinished()
            bench.onUpdateSessionReleased = { bench.attached = otherScreenIdentity; return replacementRuns }

            await #expect(throws: DeviceFirmwareUpdateError.self) {
                try await bench.coordinator.installAndActivate(image: reconnectArtifact())
            }
            await bench.checkFinished()

            #expect(bench.reboot.restarted == [])
            #expect(bench.reboot.refused == [])
            #expect(try await bench.journal.load()?.screenIdentity?.rawValue == testScreenIdentity)
            #expect(await bench.coordinator.snapshot().failure?.keepsUnattributedRecord == true)

            bench.attached = testScreenIdentity
            try await bench.connect(4, runningNewImage: true)
            await bench.checkFinished()
            #expect(!(await bench.hasPendingUpdate()))
            #expect(await bench.workflow.snapshot().phase == .idle)
        }
    }

    @Test
    func anUpdateThroughAScreenWithoutAnIdentityIsEndedOnlyByTheUser() async throws {
        try await withBench { bench in
            bench.attached = nil
            try await bench.connect(1, runningNewImage: false)
            await bench.checkFinished()

            await #expect(throws: DeviceFirmwareUpdateError.self) {
                try await bench.coordinator.installAndActivate(image: reconnectArtifact())
            }
            try await bench.connect(4, runningNewImage: true)
            await bench.checkFinished()

            #expect(bench.reboot.restarted == [])
            #expect(await bench.hasPendingUpdate())
            #expect(await bench.workflow.snapshot().failure?.keepsUnattributedRecord == true)

            // Retry on the firmware page.
            try await bench.workflow.resetFailedUpdate()

            #expect(!(await bench.hasPendingUpdate()))
            #expect(await bench.workflow.snapshot().phase == .idle)
        }
    }

    @Test
    func anUpdateIsConfirmedAfterTheSimulatedDeviceHeldTheEndpointDuringIt() async throws {
        try await withBench { bench in
            try await bench.connect(1, runningNewImage: false)
            await bench.checkFinished()
            bench.onPrepared = {
                await bench.screenLeavesNormalService()
                await bench.simulatedDeviceTakesOver()
            }

            await #expect(throws: (any Error).self) {
                try await bench.coordinator.installAndActivate(image: reconnectArtifact())
            }
            #expect(try await bench.journal.load()?.screenIdentity?.rawValue == testScreenIdentity)

            await bench.simulatedDeviceYields()
            try await bench.connect(10, runningNewImage: true)
            await bench.checkFinished()

            #expect(!(await bench.hasPendingUpdate()))
        }
    }

    @Test(.bug(id: "pending-update-not-rechecked-on-reconnect",
               "a pending update was not read again when the Screen reconnected, only when the firmware page was opened"))
    func aPendingUpdateIsConfirmedWhenTheScreenReconnects() async throws {
        try await withBench { bench in
            _ = try await bench.journal.reserve(reconnectRecord())

            try await bench.connect(1, runningNewImage: true)

            await eventuallyHolds { await !bench.hasPendingUpdate() }
            await eventuallyHolds { await bench.workflow.snapshot().phase == .idle }
        }
    }

    @Test
    func reconnectingWithoutAPendingUpdateDoesNotReadTheDevice() async throws {
        try await withBench { bench in
            try await bench.connect(1, runningNewImage: true)
            await bench.checkFinished()
            try await bench.connect(2, runningNewImage: true)
            await bench.checkFinished()

            #expect(await bench.screen.inspections == 0)
        }
    }

    @Test(.bug(id: "pending-update-given-up-while-self-verifying",
               "an update stayed unconfirmed on a Screen that was still verifying itself when it reconnected"))
    func aScreenStillVerifyingItselfIsConfirmedOnceItSettles() async throws {
        try await withBench { bench in
            _ = try await bench.journal.reserve(reconnectRecord())
            // More reads than one check makes.
            await bench.screen.verifyingItself(reads: 7)

            try await bench.connect(1, runningNewImage: true)
            await bench.checkFinished()

            #expect(!(await bench.hasPendingUpdate()))
            #expect(await bench.workflow.snapshot().phase == .idle)
        }
    }

    @Test
    func aScreenThatNeverSettlesIsGivenUpAfterItsVerificationWindow() async throws {
        let waited = RecordedWaits()
        try await withBench(sleep: { waited.add($0) }) { bench in
            _ = try await bench.journal.reserve(reconnectRecord())
            await bench.screen.verifyingItself(reads: .max)

            try await bench.connect(1, runningNewImage: true)
            await bench.checkFinished()

            // Longer than the 20 s the firmware may take, and it does end.
            #expect(waited.total > .seconds(20))
            #expect(waited.total < .seconds(60))
            #expect(try await bench.journal.load() == reconnectRecord())
            #expect(await bench.workflow.snapshot().phase == .outcomeUnknown)
        }
    }

    @Test
    func aNewConnectionIsCheckedWithoutWaitingForTheOldOnesRetries() async throws {
        let waited = RecordedWaits()
        let untilCancelled: @Sendable (UInt64) async throws -> Void = { nanoseconds in
            waited.add(nanoseconds)
            // wait-exempt: the wait under test, which only a newer binding ends.
            try await Task.sleep(for: .seconds(3600))
        }
        try await withBench(sleep: untilCancelled) { bench in
            _ = try await bench.journal.reserve(reconnectRecord())
            await bench.screen.verifyingItself(reads: .max)
            try await bench.connect(1, runningNewImage: true)
            await eventuallyHolds("the first connection's check waits to read again") { waited.total > .zero }

            await bench.screen.verifyingItself(reads: 0)
            try await bench.connect(2, runningNewImage: true)

            await eventuallyHolds { await !bench.hasPendingUpdate() }
        }
    }

    @Test(.bug(id: "committed-restart-loop-across-reconnects",
               "a device that never boots the new image would be restarted again after every reconnect"))
    func aDeviceThatNeverBootsTheNewImageIsRestartedTwiceOverManyReconnects() async throws {
        try await withBench { bench in
            _ = try await bench.journal.reserve(reconnectRecord())

            for generation in UInt64(1)...4 {
                try await bench.connect(generation, runningNewImage: false)
                await bench.checkFinished()
            }

            #expect(bench.reboot.count == 2)
            #expect(try await bench.journal.load() == reconnectRecord())
            #expect(await bench.workflow.snapshot().phase == .outcomeUnknown)
        }
    }

    @Test(.bug(id: "reconnect-check-restarts-screen-during-dictation",
               "reconnecting during a dictation restarted the Screen to confirm a pending update"))
    func aPendingUpdateIsLeftAloneUntilDictationEnds() async throws {
        let dictation = DictationDouble()
        try await withBench(isVoiceBusy: { await dictation.isBusy },
                            sleep: { _ in await dictation.waited() }) { bench in
            _ = try await bench.journal.reserve(reconnectRecord())

            try await bench.connect(1, runningNewImage: false)
            // Far more waits than there are rechecks, unless the check goes ahead.
            await eventuallyHolds {
                let waits = await dictation.waits
                let restarts = await bench.reboot.count
                return waits == DictationDouble.heldWait || restarts > 0
            }
            #expect(await bench.screen.inspections == 0)
            #expect(bench.reboot.count == 0)

            await dictation.end()
            await bench.checkFinished()

            #expect(bench.reboot.count == 2)
        }
    }

    @Test(.bug(id: "reconnect-check-restarts-screen-during-dictation",
               "a dictation started while the Screen was being read was cut off by the restart that followed"))
    func aDictationStartedDuringTheCheckPostponesTheRestartUntilItEnds() async throws {
        let dictation = DictationDouble(isBusy: false)
        // No rechecks to spare: the check that held its restart must not count as one.
        try await withBench(isVoiceBusy: { await dictation.isBusy },
                            sleep: { _ in await dictation.waited() },
                            recheckLimit: 0) { bench in
            _ = try await bench.journal.reserve(reconnectRecord())
            await bench.screen.duringNextRead { await dictation.begin() }

            try await bench.connect(1, runningNewImage: false)
            await eventuallyHolds {
                let waits = await dictation.waits
                let restarts = await bench.reboot.count
                return waits == DictationDouble.heldWait || restarts > 0
            }
            #expect(bench.reboot.count == 0)

            await dictation.end()
            await bench.checkFinished()

            // Both restarts of the budget are still there.
            #expect(bench.reboot.count == 2)
        }
    }

    @Test
    func aScreenThatReconnectsWhileVoiceIsBeingAskedIsNotRestarted() async throws {
        let voice = VoiceAnswerDouble()
        try await withBench(isVoiceBusy: { await voice.isBusy() }) { bench in
            _ = try await bench.journal.reserve(reconnectRecord())
            // Voice is asked once more between the read that wants a restart and the restart itself.
            voice.beforeAnswering = {
                guard await bench.screen.inspections > 0 else { return }
                voice.beforeAnswering = nil
                do { try await bench.connect(2, runningNewImage: true) } catch { Issue.record(error) }
            }

            try await bench.connect(1, runningNewImage: false)
            await eventuallyHolds { await !bench.hasPendingUpdate() }
            await bench.checkFinished()

            #expect(bench.reboot.count == 0)
        }
    }

    @Test
    func anUpdateIsConfirmedOnceTheOperationHoldingTheReconnectedScreenEnds() async throws {
        let operation = HeldOperationDouble()
        // No rechecks to spare: waiting for the Screen must not use one up.
        try await withBench(sleep: { _ in await operation.waited() }, recheckLimit: 0) { bench in
            _ = try await bench.journal.reserve(reconnectRecord())
            await operation.hold(bench.coordinator)

            try await bench.connect(1, runningNewImage: true)
            await bench.checkFinished()
            await operation.end()

            #expect(!(await bench.hasPendingUpdate()))
            #expect(await bench.workflow.snapshot().phase == .idle)
        }
    }

    @Test(.bug(id: "pending-mic-update-never-checked",
               "a controller or receiver update that ended unconfirmed stayed pending: nothing read the device again"))
    func aPendingReceiverUpdateIsConfirmedWhenItsScreenConnects() async throws {
        try await withBench { bench in
            try await bench.micJournal.reserve(pendingMicRecord(.rx))
            await bench.peripherals.report(revision: pendingMicRevision)

            try await bench.connect(1, runningNewImage: true)
            await bench.checkFinished()

            #expect(try await bench.micJournal.load() == nil)
            #expect(await bench.workflow.snapshot().phase == .idle)
        }
    }

    @Test
    func aPendingControllerUpdateIsLeftToTheUserWhenAScreenConnects() async throws {
        try await withBench { bench in
            try await bench.micJournal.reserve(pendingMicRecord(.tx))
            await bench.peripherals.report(revision: pendingMicRevision)

            try await bench.connect(1, runningNewImage: true)
            await bench.checkFinished()
            try await bench.connect(2, runningNewImage: true)
            await bench.checkFinished()

            #expect(await bench.peripherals.queries == 0)
            #expect(try await bench.micJournal.load() == pendingMicRecord(.tx))
            #expect(await bench.workflow.snapshot().phase == .failed)
        }
    }

    @Test
    func aPendingReceiverUpdateIsReadOnlyAfterDictationEnds() async throws {
        let dictation = DictationDouble()
        try await withBench(isVoiceBusy: { await dictation.isBusy },
                            sleep: { _ in await dictation.waited() }) { bench in
            try await bench.micJournal.reserve(pendingMicRecord(.rx))
            await bench.peripherals.report(revision: pendingMicRevision)

            try await bench.connect(1, runningNewImage: true)
            await eventuallyHolds {
                let waits = await dictation.waits
                let queries = await bench.peripherals.queries
                return waits == DictationDouble.heldWait || queries > 0
            }
            #expect(await bench.peripherals.queries == 0)

            await dictation.end()
            await bench.checkFinished()

            #expect(try await bench.micJournal.load() == nil)
        }
    }

    private func withBench(
        isVoiceBusy: @escaping @Sendable () async -> Bool = { false },
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { _ in },
        recheckLimit: Int = 8,
        _ body: (ReconnectBench) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("screen-reconnect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bench = ReconnectBench(
            directory: directory, isVoiceBusy: isVoiceBusy, sleep: sleep, recheckLimit: recheckLimit)
        defer { bench.reboot.comeBack = nil }
        try await body(bench)
    }
}

/// What a connected Screen runs, against the update the record names.
enum ScreenImage: CaseIterable, Sendable {
    case awaitingRestart, updated, anotherVersion
}

@MainActor
private final class ReconnectBench {
    /// The USB serial of the Screen the next connection finds.
    var attached: String? = testScreenIdentity
    /// Runs when the update session has let the Screen go; says what the one connected next runs.
    var onUpdateSessionReleased: (() -> ScreenImage)?
    /// Runs once the image is written, before END.
    var onPrepared: (() async -> Void)?
    let real = RuntimeTransportDouble()
    let screen = ScreenBehindTheRuntimeDouble()
    let reboot = RebootDouble()
    let journal: ScreenFirmwareActivationJournal
    let micJournal: MicFirmwareActivationJournal
    let peripherals = LightQueriesDouble()
    let coordinator: ScreenFirmwareUpdateCoordinator
    let workflow: DeviceFirmwareWorkflowCoordinator
    private let reconnect: ScreenFirmwareReconnectCoordinator
    private let endpoint: ActiveDeviceEndpoint
    private let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
    private let store = DeviceEndpointStore()
    private let registryFeed: Task<Void, Never>
    private var simulatedDeviceHoldsTheEndpoint = false

    private var screenEndpoint: DeviceEndpointSnapshot? {
        store.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
    }

    init(directory: URL, isVoiceBusy: @escaping @Sendable () async -> Bool,
         sleep: @escaping @Sendable (UInt64) async throws -> Void, recheckLimit: Int) {
        let endpoint = ActiveDeviceEndpoint(
            transport: real, projectionPublisher: ProjectionPortDouble(), diagnostics: real, pluginInput: real,
            simulated: SimulatedEndpointDouble())
        self.endpoint = endpoint
        endpoint.follow(arbitration.stream)
        registryFeed = Task { [store, states = endpoint.connectionStates] in
            for await state in states {
                store.ingestScreenConnectionState(state)
            }
        }
        journal = ScreenFirmwareActivationJournal(
            fileURL: directory.appendingPathComponent("screen-activation.json"))
        coordinator = ScreenFirmwareUpdateCoordinator(
            transfer: FirmwareTransferDouble(
                onPrepared: { [reboot] in await reboot.imageWritten() },
                onRelease: { [reboot] in await reboot.releaseUpdateSession() }),
            deviceInspector: endpoint.renumbering(screen),
            activationJournal: journal,
            currentScreenEndpoint: { [store] in
                store.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
            },
            physicalScreenState: { [endpoint] in await endpoint.physicalScreenState },
            restartDevice: { [restarter = endpoint.renumbering(restarter: reboot)] in
                try await restarter.restartCurrentDevice(expectedGeneration: $0)
            },
            isVoiceBusy: isVoiceBusy,
            activationReconciliationAttempts: 3,
            activationReconciliationDelayNanoseconds: 0,
            sleep: { _ in })
        let unused = UnusedPeripheralDouble()
        let workflowEngine = WorkflowEngineDouble()
        micJournal = MicFirmwareActivationJournal(url: directory.appendingPathComponent("mic-activation.json"))
        let device = DeviceFirmwareUpdateCoordinator(
            screen: coordinator, controller: workflowEngine, screenInspector: unused, micInspector: unused,
            provider: unused, journal: micJournal, lightQueries: peripherals,
            physicalScreenState: { [endpoint] in await endpoint.physicalScreenState },
            isVoiceBusy: isVoiceBusy,
            stableDuration: .zero, confirmationPollInterval: .milliseconds(10))
        workflow = DeviceFirmwareWorkflowCoordinator(
            device: device, screen: coordinator, controller: workflowEngine, display: workflowEngine)
        reconnect = ScreenFirmwareReconnectCoordinator(
            endpoints: store, workflow: workflow,
            isVoiceBusy: isVoiceBusy, recheckLimit: recheckLimit, sleep: sleep)
        reboot.imagePrepared = { [weak self] in await self?.onPrepared?() }
        reboot.updateSessionReleased = { [weak self] in await self?.releaseUpdateSession() }
    }

    deinit { registryFeed.cancel() }

    /// A journal that cannot be read counts as pending.
    func hasPendingUpdate() async -> Bool {
        do { return try await journal.load() != nil } catch { return true }
    }

    /// Returns once the check of the current binding, with all its retries, has ended.
    func checkFinished() async {
        await eventuallyHolds("the check of the current binding starts") { [self] in
            await reconnect.checkedGeneration == screenEndpoint?.bindingGeneration
        }
        await reconnect.check?.value
    }

    private func screenIs(_ status: DeviceEndpointStatus) async {
        await eventuallyHolds("the Screen is \(status)") { [self] in await screenEndpoint?.status == status }
    }

    /// The runtime numbers a connection anew when an update session opens on it and again when it is released.
    private func releaseUpdateSession() async {
        guard let opened = reboot.connection?.rawValue, !simulatedDeviceHoldsTheEndpoint else { return }
        reboot.connection = .init(rawValue: opened + 1)
        await screenLeavesNormalService()
        let running = onUpdateSessionReleased?() ?? .awaitingRestart
        do { try await connect(opened + 2, running: running) } catch { Issue.record(error) }
    }

    /// The state of an open connection an update session holds or a restart is ending; it still names the Screen.
    func screenLeavesNormalService() async {
        real.connections.continuation.yield(ScreenConnectionState(
            phase: .degraded, bindingGeneration: reboot.connection,
            deviceInstanceIdentity: attached.map { .init(rawValue: $0) }))
        await screenIs(.degraded)
    }

    /// The simulated device takes the endpoint and hands it back.
    func passThroughTheSimulatedDevice() async throws {
        await screenLeavesNormalService()
        await simulatedDeviceTakesOver()
        await simulatedDeviceYields()
    }

    func simulatedDeviceTakesOver() async {
        arbitration.continuation.yield(.simulator)
        await eventuallyHolds("the simulated device holds the endpoint") { [store] in
            store.endpointState.isLoopback
        }
        simulatedDeviceHoldsTheEndpoint = true
    }

    func simulatedDeviceYields() async {
        arbitration.continuation.yield(.physicalDevice)
        // The simulated device yields as disconnected; the physical one is bound again by its next ready connection.
        await screenIs(.disconnected)
        simulatedDeviceHoldsTheEndpoint = false
    }

    /// The runtime opens a connection with `generation` of its own counter and finds the Screen running the given image.
    func connect(_ generation: UInt64, runningNewImage: Bool) async throws {
        try await connect(generation, running: runningNewImage ? .updated : .awaitingRestart)
    }

    func connect(_ generation: UInt64, running image: ScreenImage) async throws {
        reboot.connection = .init(rawValue: generation)
        await screen.connected(generation: .init(rawValue: generation), running: image)
        let previous = screenEndpoint?.bindingGeneration
        real.connections.continuation.yield(readyState(generation))
        await eventuallyHolds("the Screen binds again on connection \(generation)") { [self] in
            let now = await screenEndpoint
            return now?.status == .ready && now?.bindingGeneration != previous
        }
    }

    /// The restart after the commit: the Screen boots the new image and the runtime reports it again.
    func comeBack(_ comeback: ScreenFirmwareReconnectTests.Comeback) async throws {
        let last = try #require(reboot.connection).rawValue
        switch comeback {
        case .sameRuntime:
            try await connect(last + 1, runningNewImage: true)
        case .restartedRuntime:
            // The client names the last binding when its session ends; a new helper numbers far above it.
            real.connections.continuation.yield(ScreenConnectionState(
                phase: .disconnected, bindingGeneration: .init(rawValue: last)))
            await screenIs(.disconnected)
            try await connect(1_000_000, runningNewImage: true)
        case .afterTheSimulatedDevice:
            try await passThroughTheSimulatedDevice()
            try await connect(last + 1, runningNewImage: true)
        }
    }

    private func readyState(_ generation: UInt64) -> ScreenConnectionState {
        ScreenConnectionState(
            phase: .ready,
            deviceInfo: ScreenDeviceInfo(
                deviceID: "SlashVibe-AABB", firmwareVersion: "test", taskCapacity: 32, transportKind: .cdc,
                supportsInputReturn: true, supportsSemanticInteraction: true),
            bindingGeneration: .init(rawValue: generation),
            deviceInstanceIdentity: attached.map { .init(rawValue: $0) })
    }
}

/// The Screen behind the runtime: an inspection answers with the runtime's own generation of the live connection.
private actor ScreenBehindTheRuntimeDouble: ScreenFirmwareDeviceInspector {
    private(set) var reads: [EndpointBindingGeneration] = []
    var inspections: Int { reads.count }
    private var generation: EndpointBindingGeneration?
    private var image = ScreenImage.awaitingRestart
    private var verifyingReads = 0
    private var nextRead: (@Sendable () async -> Void)?

    /// Runs `action` while the next inspection is under way.
    func duringNextRead(_ action: @escaping @Sendable () async -> Void) { nextRead = action }

    /// The next `reads` inspections find the image still verifying itself.
    func verifyingItself(reads: Int) { verifyingReads = reads }

    func connected(generation: EndpointBindingGeneration, running image: ScreenImage) {
        self.generation = generation
        self.image = image
    }

    func queryRunningFirmwareVersion() throws -> String { throw ScreenFirmwareDeviceInspectionError.deviceNotReady }

    func inspectCurrentDevice() async throws -> ScreenFirmwareDeviceObservation {
        guard let generation else { throw ScreenFirmwareDeviceInspectionError.deviceNotReady }
        reads.append(generation)
        if let action = nextRead {
            nextRead = nil
            await action()
        }
        let verifying = verifyingReads > 0
        if verifying { verifyingReads -= 1 }
        return ScreenFirmwareDeviceObservation(
            bindingGeneration: generation,
            applicationName: "slashvibe_screen",
            version: image == .updated ? "2.4.1" : "2.4.0",
            runningPartition: image == .updated ? "ota_1" : "ota_0",
            configuredPartition: image == .anotherVersion ? "ota_0" : "ota_1",
            health: .init(state: verifying ? "pending_verify" : "valid", pendingVerify: verifying))
    }
}

/// A dictation that lasts from the start, or from `begin()`, until `end()`. It holds the check at one of its waits, so the test can look at what was done by then.
private actor DictationDouble {
    static let heldWait = 20
    private(set) var isBusy: Bool
    private(set) var waits = 0
    private var held: CheckedContinuation<Void, Never>?

    init(isBusy: Bool = true) { self.isBusy = isBusy }

    func begin() { isBusy = true }

    func waited() async {
        waits += 1
        if isBusy, waits == Self.heldWait {
            await withCheckedContinuation { held = $0 }
        }
    }

    func end() {
        isBusy = false
        held?.resume()
        held = nil
    }
}

/// Voice that is never busy, and can have something happen before it says so.
@MainActor
private final class VoiceAnswerDouble {
    var beforeAnswering: (() async -> Void)?

    func isBusy() async -> Bool {
        await beforeAnswering?()
        return false
    }
}

/// Another firmware operation that holds the Screen until the check has waited for it a few times, or `end()`.
private actor HeldOperationDouble {
    private var waits = 0
    private var release: AsyncStream<Void>.Continuation?
    private var operation: Task<Void, any Error>?

    func hold(_ coordinator: ScreenFirmwareUpdateCoordinator) async {
        let started = AsyncStream<Void>.makeStream()
        let released = AsyncStream<Void>.makeStream()
        release = released.continuation
        operation = Task {
            try await coordinator.withPeripheralMaintenance(requiresResolvedActivation: false) {
                started.continuation.finish()
                for await _ in released.stream {}
            }
        }
        for await _ in started.stream {}
    }

    func waited() async {
        waits += 1
        if waits == 3 { await end() }
    }

    func end() async {
        release?.finish()
        _ = await operation?.result
    }
}

private final class RecordedWaits: @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 0

    var total: Duration { .nanoseconds(lock.withLock { nanoseconds }) }

    func add(_ wait: UInt64) { lock.withLock { nanoseconds += wait } }
}

/// The runtime's side of a restart: it knows the number of the live connection and writes nothing for any other.
@MainActor
private final class RebootDouble: ScreenFirmwareDeviceRestartPort {
    /// The runtime's own number of the live connection.
    var connection: EndpointBindingGeneration?
    /// The connections a restart was written to, and the numbers of the requests that were refused.
    private(set) var restarted: [EndpointBindingGeneration] = []
    private(set) var refused: [EndpointBindingGeneration] = []
    var count: Int { restarted.count }
    /// Runs while the request is on its way to the runtime.
    var beforeAccepting: (() async throws -> Void)?
    var comeBack: (() async throws -> Void)?
    var imagePrepared: (() async -> Void)?
    var updateSessionReleased: (() async -> Void)?

    func imageWritten() async { await imagePrepared?() }
    func releaseUpdateSession() async { await updateSessionReleased?() }

    func restartCurrentDevice(expectedGeneration: EndpointBindingGeneration) async throws {
        try await beforeAccepting?()
        guard let connection else { throw ScreenFirmwareDeviceRestartError.deviceNotReady }
        guard connection == expectedGeneration else {
            refused.append(expectedGeneration)
            throw ScreenFirmwareDeviceRestartError.notSent
        }
        restarted.append(connection)
        try await comeBack?()
    }
}

/// The image inspectors and the maintenance session of the device coordinator, which no check of a pending update reaches.
private struct UnusedPeripheralDouble: ScreenFirmwareImageInspector, MicFirmwareImageInspector, MicFirmwareSessionStarter {
    func inspectImage(at url: URL, manifestURL: URL?) throws -> ScreenFirmwareImageArtifact {
        throw DeviceFirmwareUpdateError.invalidRequest("unused")
    }

    func inspect(target: DeviceFirmwareTarget, imageURL: URL, manifestURL: URL?) throws -> MicFirmwareArtifact {
        throw DeviceFirmwareUpdateError.invalidRequest("unused")
    }

    func acquire(target: DeviceFirmwareTarget) async throws -> any MicFirmwareSession {
        throw DeviceFirmwareUpdateError.invalidRequest("unused")
    }
}

private func reconnectArtifact() -> ScreenFirmwareImageArtifact {
    let contents = Data((0..<32).map { UInt8($0) })
    return ScreenFirmwareImageArtifact(
        metadata: ScreenFirmwareImageMetadata(
            url: URL(fileURLWithPath: "/tmp/screen.bin"),
            displayName: "screen.bin",
            projectName: "slashvibe_screen",
            version: "2.4.1",
            buildDate: "Aug 13 2026 20:00:00",
            byteCount: contents.count,
            sha256: SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()),
        contents: contents)
}

private func reconnectRecord() -> ScreenFirmwareActivationRecord {
    ScreenFirmwareActivationRecord(
        operationID: UUID(uuidString: "6F0B1C52-6C4E-4C0B-9D49-1F0E9A7A2D31")!,
        imageSHA256: String(repeating: "ab", count: 32),
        imageProjectName: "slashvibe_screen",
        imageVersion: "2.4.1",
        imageByteCount: 32,
        targetPartition: "ota_1",
        createdAt: Date(timeIntervalSince1970: 100),
        screenIdentity: .init(rawValue: testScreenIdentity))
}
