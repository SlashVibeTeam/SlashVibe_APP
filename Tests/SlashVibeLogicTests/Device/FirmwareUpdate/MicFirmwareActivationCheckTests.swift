import Foundation
@testable import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

/// What asking for the status of a pending controller or receiver update concludes from the device.
@Suite
struct MicFirmwareActivationCheckTests {
    enum Evidence: String, CaseIterable, Sendable {
        case queryError, noRevision, rebootPending
    }

    /// Records whose result no read can attribute to the device it was made on.
    enum Unattributable: String, CaseIterable, Sendable {
        case controller, recordWithoutScreen, screenWithoutIdentity
        case anotherScreenOnTheSameRevision, anotherScreenOnAnotherRevision

        var target: DeviceFirmwareTarget { self == .controller ? .tx : .rx }

        var record: MicFirmwareActivationRecord {
            pendingMicRecord(target, screen: self == .recordWithoutScreen ? nil : testScreenIdentity)
        }

        var attachedScreen: String? {
            switch self {
            case .screenWithoutIdentity: nil
            case .anotherScreenOnTheSameRevision, .anotherScreenOnAnotherRevision: otherScreenIdentity
            case .controller, .recordWithoutScreen: testScreenIdentity
            }
        }

        var attachedRevision: UInt32 { self == .anotherScreenOnAnotherRevision ? 1 : pendingMicRevision }
    }

    enum ConnectionChange: CaseIterable, Sendable {
        case disconnected, reconnected, anotherScreen
    }

    @Test
    func anUpdateTheDeviceDidNotTakeIsReportedAsFailedAndCanBeRetried() async throws {
        let fixture = try MicImageFixture(target: .rx)
        defer { fixture.remove() }
        let session = MicSessionDouble()
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let pair = makeCoordinator(session: session, journal: journal, lightQueries: LightQueriesDouble(revisions: [1]))

        let checked = try await pair.device.status(target: .rx)

        #expect(checked.phase == .failed)
        #expect(checked.failure?.requiresReconciliation == false)
        #expect(await journal.pending == nil)
        // The check opens no maintenance session.
        #expect(await session.acquires == 0)
        #expect(try await pair.device.install(target: .rx, imageURL: fixture.image).phase == .succeeded)
    }

    @Test(arguments: Unattributable.allCases)
    func aResultNoReadCanAttributeIsAFailedTaskThatOnlyTheUserEnds(_ unattributable: Unattributable) async throws {
        let target = unattributable.target
        let fixture = try MicImageFixture(target: target)
        defer { fixture.remove() }
        let session = MicSessionDouble()
        let journal = MicJournalDouble()
        try await journal.reserve(unattributable.record)
        let peripherals = LightQueriesDouble(revisions: [unattributable.attachedRevision])
        let pair = makeCoordinator(session: session, journal: journal, lightQueries: peripherals,
                                   screenEndpoint: ScreenEndpointDouble(unattributable.attachedScreen))

        let checked = try await pair.device.status(target: target)

        #expect(checked.phase == .failed)
        #expect(checked.failure?.keepsUnattributedRecord == true)
        for identity in [testScreenIdentity, otherScreenIdentity] {
            #expect(checked.failure?.description.contains(identity) == false)
            #expect(checked.failure?.diagnostic?.contains(identity) == false)
        }
        #expect(await peripherals.queries == 0)
        await #expect(throws: DeviceFirmwareUpdateError.unresolvedActivation) {
            try await pair.device.install(target: target, imageURL: fixture.image)
        }
        #expect(await session.acquires == 0)
        // Asking again, as a reconnect does, ends nothing.
        #expect(try await pair.device.status(target: target).phase == .failed)
        #expect(await journal.pending == unattributable.record)
        #expect(await journal.archived.isEmpty)

        try await pair.device.resetFailedUpdate()

        #expect(await journal.archived == [unattributable.record])
        #expect(try await pair.device.install(target: target, imageURL: fixture.image).phase == .succeeded)
    }

    @Test
    func aBatchStartedOverSuchARecordShowsItAndSendsNothing() async throws {
        let fixture = try MicImageFixture(target: .rx)
        defer { fixture.remove() }
        let session = MicSessionDouble()
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.tx))
        let display = WorkflowDisplayDouble()
        let pair = makeCoordinator(session: session, journal: journal)
        let workflow = DeviceFirmwareWorkflowCoordinator(
            device: pair.device, screen: pair.screen, controller: ReadyController(), display: display)

        let result = try await workflow.installStagedUpdate(files: [
            .rx: .init(imageURL: fixture.image, manifestURL: nil, totalBytes: Int64(fixture.bytes.count)),
        ])

        #expect(result.phase == .failed)
        #expect(result.failure?.keepsUnattributedRecord == true)
        #expect(await display.phases.isEmpty)
        #expect(await session.acquires == 0)
        #expect(await journal.pending == pendingMicRecord(.tx))
    }

    @Test
    func theScreenTheUpdateWentThroughComingBackConcludesTheResult() async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let screen = ScreenEndpointDouble(otherScreenIdentity)
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal,
                                   lightQueries: LightQueriesDouble(revisions: [pendingMicRevision]),
                                   screenEndpoint: screen)
        let workflow = DeviceFirmwareWorkflowCoordinator(
            device: pair.device, screen: pair.screen, controller: ReadyController(), display: WorkflowDisplayDouble())
        await workflow.refresh()
        #expect(await workflow.snapshot().phase == .failed)

        await screen.reconnect(testScreenIdentity)
        await workflow.refresh()

        #expect(await workflow.snapshot().phase == .idle)
        #expect(await journal.pending == nil)
    }

    @Test
    func aReceiverResultStaysPendingWhileNoScreenIsReady() async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let peripherals = LightQueriesDouble(revisions: [pendingMicRevision])
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal, lightQueries: peripherals,
                                   screenEndpoint: ScreenEndpointDouble(phase: .disconnected))

        let checked = try await pair.device.status(target: .rx)

        #expect(checked.phase == .outcomeUnknown)
        #expect(checked.failure?.requiresReconciliation == true)
        #expect(await peripherals.queries == 0)
        #expect(await journal.pending == pendingMicRecord(.rx))
    }

    @Test(arguments: ConnectionChange.allCases)
    func aConnectionThatChangesDuringTheReadLeavesTheResultPending(change: ConnectionChange) async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let gate = MicTestGate()
        let screen = ScreenEndpointDouble()
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal,
                                   lightQueries: LightQueriesDouble(revisions: [pendingMicRevision], gate: gate),
                                   screenEndpoint: screen)
        let status = Task { try await pair.device.status(target: .rx) }
        await gate.waitUntilEntered()

        switch change {
        case .disconnected: await screen.disconnect()
        case .reconnected: await screen.reconnect(testScreenIdentity)
        case .anotherScreen: await screen.reconnect(otherScreenIdentity)
        }
        await gate.open()

        let checked = try await status.value
        #expect(checked.phase == .outcomeUnknown)
        #expect(checked.failure?.requiresReconciliation == true)
        #expect(await journal.pending == pendingMicRecord(.rx))
        // The same Screen on its new connection is read again.
        if change == .reconnected { #expect(try await pair.device.status(target: .rx).phase == .idle) }
    }

    @Test
    func dictationStartingDuringTheReadKeepsTheUpdatePending() async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let peripherals = LightQueriesDouble(revisions: [pendingMicRevision])
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal, lightQueries: peripherals,
                                   isVoiceBusy: { await peripherals.queries >= 1 })

        let checked = try await pair.device.status(target: .rx)

        #expect(checked.phase == .outcomeUnknown)
        #expect(await peripherals.queries == 1)
        #expect(await journal.pending == pendingMicRecord(.rx))
    }

    /// The file as the app wrote it before a record named the Screen.
    @Test
    func aRecordWrittenWithoutAScreenIsKeptAsItIsAndNotConcluded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mic-record-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("mic-activation.json")
        let written = Data(("""
            {"version":1,"pending":{"operationID":"0D8C5B7E-3D0B-4C55-9D5A-7C3E2B1A9F42","createdAt":-978307100,\
            "image":{"target":"rx","productID":"AC710RX","version":"1.2.3.4","revision":16909060,"byteCount":400,\
            "sha256":"\(String(repeating: "cd", count: 32))"}}}
            """).utf8)
        try written.write(to: url)
        let journal = MicFirmwareActivationJournal(url: url)
        let peripherals = LightQueriesDouble(revisions: [pendingMicRevision])
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal, lightQueries: peripherals)
        try #require(try await journal.load() == pendingMicRecord(.rx, screen: nil))

        let checked = try await pair.device.status(target: .rx)

        #expect(checked.phase == .failed)
        #expect(checked.failure?.keepsUnattributedRecord == true)
        #expect(await peripherals.queries == 0)
        #expect(try Data(contentsOf: url) == written)
    }

    @Test(arguments: Evidence.allCases)
    func anUpdateTheDeviceCannotAnswerForStaysPending(evidence: Evidence) async throws {
        let target = DeviceFirmwareTarget.rx
        let fixture = try MicImageFixture(target: target)
        defer { fixture.remove() }
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(target))
        let peripherals = LightQueriesDouble(
            revisions: [evidence == .noRevision ? 0 : pendingMicRevision],
            state: evidence == .rebootPending ? 6 : 0,
            error: evidence == .queryError ? .timeout : nil)
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal, lightQueries: peripherals,
                                   settleTimeout: .milliseconds(30))

        let checked = try await pair.device.status(target: target)

        #expect(checked.phase == .outcomeUnknown)
        #expect(checked.failure?.requiresReconciliation == true)
        #expect(checked.failure?.diagnostic != nil)
        #expect(await journal.pending == pendingMicRecord(target))
        await #expect(throws: DeviceFirmwareUpdateError.unresolvedActivation) {
            try await pair.device.install(target: target, imageURL: fixture.image)
        }
    }

    @Test
    func aTargetRevisionThatDoesNotLastIsNotReportedAsSuccess() async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let peripherals = LightQueriesDouble(revisions: [pendingMicRevision, 1])
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal,
                                   stableDuration: .milliseconds(100), lightQueries: peripherals)

        let checked = try await pair.device.status(target: .rx)

        #expect(checked.phase == .failed)
        #expect(checked.observation?.revision == 1)
    }

    @Test
    func dictationStartingPartWayStopsTheReadsAndKeepsTheUpdatePending() async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let peripherals = LightQueriesDouble(revisions: [pendingMicRevision])
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal, stableDuration: .seconds(2),
                                   lightQueries: peripherals, isVoiceBusy: { await peripherals.queries >= 2 })

        let checked = try await pair.device.status(target: .rx)

        #expect(checked.phase == .outcomeUnknown)
        #expect(await peripherals.queries == 2)
        #expect(await journal.pending == pendingMicRecord(.rx))
    }

    @Test(.bug(id: "uncleared-mic-record-reported-as-failed",
               "an update whose pending record could not be cleared was reported as failed"),
          arguments: [pendingMicRevision, 1])
    func anUpdateWhoseRecordCannotBeClearedIsShownAsUnconfirmedAndLogged(revision: UInt32) async throws {
        let journal = MicJournalDouble(faultPoint: "resolve")
        try await journal.reserve(pendingMicRecord(.rx))
        let logged = LoggedLevels()
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal,
                                   lightQueries: LightQueriesDouble(revisions: [revision]),
                                   log: { logged.add($1) })
        let workflow = DeviceFirmwareWorkflowCoordinator(
            device: pair.device, screen: pair.screen, controller: ReadyController(), display: WorkflowDisplayDouble())

        await workflow.refresh()

        #expect(await workflow.snapshot().phase == .outcomeUnknown)
        #expect(await workflow.snapshot().failure?.requiresReconciliation == true)
        #expect(await journal.pending == pendingMicRecord(.rx))
        #expect(logged.levels == [.error])
    }

    @Test
    func aScreenUpdateWithNoRecordLeftIsShownAsFailedNotUnconfirmed() async throws {
        let pair = makeCoordinator(session: MicSessionDouble(), journal: MicJournalDouble(faultPoint: "archive"),
                                   screenJournal: EndableScreenJournal())
        let workflow = DeviceFirmwareWorkflowCoordinator(
            device: pair.device, screen: pair.screen, controller: ReadyController(), display: WorkflowDisplayDouble())
        await workflow.refresh()
        try #require(await workflow.snapshot().phase == .outcomeUnknown)

        // The Screen's record is ended and then the reset fails, while the page still holds the earlier result.
        await #expect(throws: MicFirmwareJournalError.self) { try await workflow.resetFailedUpdate() }

        #expect(await workflow.snapshot().phase == .failed)
        #expect(await workflow.snapshot().failure?.requiresReconciliation == false)
    }

    @Test(.bug(id: "busy-receiver-reset-reported-as-success",
               "reset-failed reported success while the receiver check still owned the pending record"))
    func resettingWhileTheReceiverIsBeingCheckedFailsAndCanBeRetried() async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let gate = MicTestGate()
        let peripherals = LightQueriesDouble(gate: gate)
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal,
                                   lightQueries: peripherals, settleTimeout: .zero)
        let workflow = DeviceFirmwareWorkflowCoordinator(
            device: pair.device, screen: pair.screen, controller: ReadyController(), display: WorkflowDisplayDouble())
        let handler = ScreenFirmwareUpdateControlHandler(
            coordinator: pair.screen, deviceCoordinator: pair.device, workflowCoordinator: workflow,
            imageInspector: ControlHandlerFixture().imageInspector)

        let check = Task { await workflow.refresh() }
        try #require(await eventuallyHolds("the status reads the receiver") { await peripherals.queries > 0 })
        await gate.waitUntilEntered()
        let response = await handler.handle(.init(id: UUID(), command: .resetFailed))
        await gate.open()
        await check.value

        #expect(await journal.pending == pendingMicRecord(.rx))
        #expect(!response.ok)
        #expect(response.error?.code == "device_update_failed")

        let retry = await handler.handle(.init(id: UUID(), command: .resetFailed))
        #expect(retry.ok)
        #expect(retry.workflowSnapshot?.phase == .idle)
        #expect(await journal.pending == nil)
        #expect(await journal.archived == [pendingMicRecord(.rx)])
    }

    @Test
    func aStatusAskedWhileTheDeviceIsBeingReadReturnsTheSameConclusion() async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let gate = MicTestGate()
        let peripherals = LightQueriesDouble(revisions: [pendingMicRevision], gate: gate)
        let pair = makeCoordinator(session: MicSessionDouble(), journal: journal, lightQueries: peripherals)
        let first = Task { try await pair.device.status(target: .rx) }
        try #require(await eventuallyHolds("the status reads the receiver") { await peripherals.queries > 0 })
        await gate.waitUntilEntered()

        let second = Task { try await pair.device.status(target: .p4) }
        // A call that waits for the check shows nothing to observe; these turns of the coordinator let it arrive while
        // the read is still held. What is asserted holds wherever it arrives.
        for _ in 0..<100 { _ = await pair.device.snapshot() }
        await gate.open()

        #expect(try await first.value.phase == .idle)
        #expect(try await second.value.phase == .idle)
        // One check: a single status query of the receiver.
        #expect(await peripherals.queries == 1)
    }
}

/// A Screen update that was sent and never confirmed, and that the user can end.
private actor EndableScreenJournal: ScreenFirmwareActivationJournalStore {
    private var record: ScreenFirmwareActivationRecord? = .init(
        operationID: UUID(), imageSHA256: String(repeating: "ab", count: 32), imageProjectName: "slashvibe_screen",
        imageVersion: "2.4.1", imageByteCount: 32, targetPartition: "ota_1", createdAt: Date(timeIntervalSince1970: 100),
        screenIdentity: .init(rawValue: testScreenIdentity))

    func load() -> ScreenFirmwareActivationRecord? { record }
    func reserve(_ record: ScreenFirmwareActivationRecord) -> ScreenFirmwareActivationReservation { .reserved }
    func resolve(operationID: UUID) -> Bool { false }
    func archiveFailedUpdate() { record = nil }
}

private final class LoggedLevels: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [LogLevel] = []

    var levels: [LogLevel] { lock.withLock { values } }

    func add(_ level: LogLevel) { lock.withLock { values.append(level) } }
}

/// The revision the update in `pendingMicRecord` carries.
let pendingMicRevision: UInt32 = 0x01020304

/// An update that was sent and never confirmed, through the Screen named; the controller's names none.
func pendingMicRecord(_ target: DeviceFirmwareTarget,
                      screen: String? = testScreenIdentity) -> MicFirmwareActivationRecord {
    MicFirmwareActivationRecord(
        operationID: UUID(uuidString: "0D8C5B7E-3D0B-4C55-9D5A-7C3E2B1A9F42")!,
        image: DeviceFirmwareImageMetadata(
            target: target, productID: target == .tx ? "AC710TX" : "AC710RX", version: "1.2.3.4",
            revision: pendingMicRevision, byteCount: 400, sha256: String(repeating: "cd", count: 32)),
        createdAt: Date(timeIntervalSince1970: 100),
        screenIdentity: target == .rx ? screen.map { .init(rawValue: $0) } : nil)
}

/// The controller and receiver as the light queries report them. The revisions are answered in order and the last one
/// repeats; with none, the status query fails. `gate` holds the first status query.
actor LightQueriesDouble: DeviceLightMaintenanceSource {
    private var revisions: [UInt32]
    private let state: UInt8
    private let error: MicFirmwareTransportError?
    private var gate: MicTestGate?
    private(set) var queries = 0

    init(revisions: [UInt32] = [], state: UInt8 = 0,
         error: MicFirmwareTransportError? = nil, gate: MicTestGate? = nil) {
        self.revisions = revisions
        self.state = state
        self.error = error
        self.gate = gate
    }

    func report(revision: UInt32) { revisions = [revision] }

    func queryRunningFirmwareVersion() throws -> String { throw ScreenFirmwareDeviceInspectionError.deviceNotReady }

    func queryControllerUSBStatus() -> ControllerUSBObservation {
        queries += 1
        return .init(connected: true, protocolReady: true)
    }

    func queryMicFirmwareStatus(target: DeviceFirmwareTarget) async throws -> MicFirmwareObservation {
        queries += 1
        if let gate {
            self.gate = nil
            await gate.enter()
        }
        if let error { throw error }
        guard let revision = revisions.first else { throw MicFirmwareTransportError.unavailable("No answer.") }
        if revisions.count > 1 { revisions.removeFirst() }
        return .init(state: state, detail: 0, nextOffset: 0, maximumChunkSize: 192, revision: revision)
    }
}
