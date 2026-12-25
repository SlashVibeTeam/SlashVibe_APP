import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import Testing

/// What asking for the status of a pending controller or receiver update concludes from the device.
@Suite
struct MicFirmwareActivationCheckTests {
    enum Evidence: String, Sendable {
        case queryError, noRevision, rebootPending, controllerAbsent
    }

    @Test(arguments: [DeviceFirmwareTarget.tx, .rx])
    func anUpdateTheDeviceDidNotTakeIsReportedAsFailedAndCanBeRetried(target: DeviceFirmwareTarget) async throws {
        let fixture = try MicImageFixture(target: target)
        defer { fixture.remove() }
        let session = MicSessionDouble()
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(target))
        // The receiver is read without a controller plugged in.
        let peripherals = LightQueriesDouble(revisions: [1], controllerReady: target == .tx)
        let pair = makeCoordinator(session: session, journal: journal, lightQueries: peripherals)

        let checked = try await pair.device.status(target: target)

        #expect(checked.phase == .failed)
        #expect(checked.failure?.requiresReconciliation == false)
        #expect(await journal.pending == nil)
        // The check opens no maintenance session.
        #expect(await session.acquires == 0)
        #expect(try await pair.device.install(target: target, imageURL: fixture.image).phase == .succeeded)
    }

    @Test(arguments: [
        (DeviceFirmwareTarget.tx, Evidence.queryError), (.rx, .queryError),
        (.tx, .noRevision), (.rx, .noRevision),
        (.tx, .rebootPending), (.rx, .rebootPending),
        (.tx, .controllerAbsent),
    ])
    func anUpdateTheDeviceCannotAnswerForStaysPending(target: DeviceFirmwareTarget, evidence: Evidence) async throws {
        let fixture = try MicImageFixture(target: target)
        defer { fixture.remove() }
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(target))
        let peripherals = LightQueriesDouble(
            revisions: [evidence == .noRevision ? 0 : pendingMicRevision],
            state: evidence == .rebootPending ? 6 : 0,
            controllerReady: evidence != .controllerAbsent,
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
        try await workflow.resetFailedUpdate()

        #expect(await workflow.snapshot().phase == .failed)
        #expect(await workflow.snapshot().failure?.requiresReconciliation == false)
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
        imageVersion: "2.4.1", imageByteCount: 32, targetPartition: "ota_1", createdAt: Date(timeIntervalSince1970: 100))

    func load() -> ScreenFirmwareActivationRecord? { record }
    func reserve(_ record: ScreenFirmwareActivationRecord) -> ScreenFirmwareActivationReservation { .reserved }
    func resolve(operationID: UUID) -> Bool { false }
    func archiveFailedUpdate(reasons: [String]) { record = nil }
}

private final class LoggedLevels: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [LogLevel] = []

    var levels: [LogLevel] { lock.withLock { values } }

    func add(_ level: LogLevel) { lock.withLock { values.append(level) } }
}

/// The revision the update in `pendingMicRecord` carries.
let pendingMicRevision: UInt32 = 0x01020304

/// An update that was sent and never confirmed.
func pendingMicRecord(_ target: DeviceFirmwareTarget) -> MicFirmwareActivationRecord {
    MicFirmwareActivationRecord(
        operationID: UUID(uuidString: "0D8C5B7E-3D0B-4C55-9D5A-7C3E2B1A9F42")!,
        image: DeviceFirmwareImageMetadata(
            target: target, productID: target == .tx ? "AC710TX" : "AC710RX", version: "1.2.3.4",
            revision: pendingMicRevision, byteCount: 400, sha256: String(repeating: "cd", count: 32)),
        createdAt: Date(timeIntervalSince1970: 100))
}

/// The controller and receiver as the light queries report them. The revisions are answered in order and the last one
/// repeats; with none, the status query fails. `gate` holds the first status query.
actor LightQueriesDouble: DeviceLightMaintenanceSource {
    private var revisions: [UInt32]
    private let state: UInt8
    private let controllerReady: Bool
    private let error: MicFirmwareTransportError?
    private var gate: MicTestGate?
    private(set) var queries = 0

    init(revisions: [UInt32] = [], state: UInt8 = 0, controllerReady: Bool = true,
         error: MicFirmwareTransportError? = nil, gate: MicTestGate? = nil) {
        self.revisions = revisions
        self.state = state
        self.controllerReady = controllerReady
        self.error = error
        self.gate = gate
    }

    func report(revision: UInt32) { revisions = [revision] }

    func queryRunningFirmwareVersion() throws -> String { throw ScreenFirmwareDeviceInspectionError.deviceNotReady }

    func queryControllerUSBStatus() -> ControllerUSBObservation {
        queries += 1
        return .init(connected: controllerReady, protocolReady: controllerReady)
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
