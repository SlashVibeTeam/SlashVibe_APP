import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure
import Testing
@testable import SlashVibeDeviceClient

@Suite
struct ScreenFirmwareBundleAbortTests {
    @Test
    func manualRecoveryCannotClearRecordsDuringActiveMaintenance() async throws {
        let fixture = AbortFixture()
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)
        try await fixture.coordinator.withPeripheralMaintenance(requiresResolvedActivation: false) {
            await #expect(throws: ScreenFirmwareUpdateError.installationAlreadyInProgress) {
                try await fixture.coordinator.resetFailedUpdate()
            }
        }
        #expect(try await fixture.journal.load() == fixture.record)
    }

    @Test
    func refreshRecoversCompleteAbortEvidenceAndAllowsAnotherInstall() async throws {
        let fixture = AbortFixture()
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)
        _ = await fixture.coordinator.refreshActivationStatus()

        #expect(try await fixture.journal.load() == nil)
        let snapshot = await fixture.coordinator.snapshot()
        #expect(snapshot.phase == .failed)
        #expect(snapshot.failure?.requiresReconciliation == false)
        #expect(snapshot.failure?.description.contains("aborted") == true)
        #expect(snapshot.allowsImageSelection)
        #expect(await fixture.transfer.calls == 0)

        // A target slot that was never activated (phase none) is likewise released by abort, without any transfer.
        let empty = AbortFixture(emptyTarget: true)
        defer { empty.remove() }
        _ = try await empty.journal.reserve(empty.record)
        let emptySnapshot = await empty.coordinator.refreshActivationStatus()
        #expect(try await empty.journal.load() == nil)
        #expect(emptySnapshot.phase == .failed)
        #expect(emptySnapshot.failure?.requiresReconciliation == false)
        #expect(emptySnapshot.allowsImageSelection)
        #expect(await empty.transfer.calls == 0)
    }

    @Test(arguments: ["elf", "project", "configured", "running", "pending", "busy",
                      "missing_health", "stale_binding", "attempted"])
    func emptyTargetAloneCannotClearAnUncertainActivation(_ fault: String) async throws {
        let fixture = AbortFixture(fault: fault, emptyTarget: true)
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)
        let snapshot = await fixture.coordinator.refreshActivationStatus()
        #expect(try await fixture.journal.load() == fixture.record)
        #expect(snapshot.failure?.requiresReconciliation == true)
        #expect(await fixture.transfer.calls == 0)
    }

    /// Only complete abort evidence releases the record: phases that did not reach abort, missing fields, identity/health/binding mismatch,
    /// and an activation already attempted must all keep the record and block image selection.
    @Test
    func incompleteIdentityOrNonAbortedStageCannotResolveTheJournal() async throws {
        let phases = ["none", "corrupt", "staging", "assets_verified", "app_prepared", "attempted"]
        let defects = [
            "bundle", "app_sha", "asset_sha", "asset_size", "slot", "project", "elf",
            "missing_bundle", "missing_app_sha", "missing_asset_sha", "missing_project", "missing_elf",
            "running", "configured", "health", "pending", "busy", "missing_health", "stale_binding",
        ]
        for fault in phases + defects {
            let fixture = AbortFixture(fault: fault)
            defer { fixture.remove() }
            _ = try await fixture.journal.reserve(fixture.record)
            await #expect(throws: (any Error).self) { try await fixture.coordinator.reconcileCurrentDevice() }
            #expect(try await fixture.journal.load() == fixture.record)
            let snapshot = await fixture.coordinator.snapshot()
            #expect(snapshot.failure?.requiresReconciliation == true)
            #expect(!snapshot.allowsImageSelection)
            #expect(await fixture.transfer.calls == 0)
        }
    }

    /// Single-image firmware reports no resource evidence, so a bundle record can never be checked again.
    @Test(arguments: [ScreenFirmwareUpdateControlCommand.status, .workflowStatus])
    func aRecordTheDeviceCanNeverCheckIsArchivedByTheNextCheckAndNotReportedAsDone(
        _ query: ScreenFirmwareUpdateControlCommand
    ) async throws {
        let fixture = AbortFixture(reportsEvidence: false)
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)
        let bytes = try Data(contentsOf: fixture.journalURL)
        let control = fixture.control()

        let response = await control.handler.handle(.init(id: UUID(), command: query))

        #expect(response.ok)
        #expect(try await fixture.journal.load() == nil)
        #expect(try fixture.archivedRecords() == [bytes])
        #expect(await fixture.coordinator.snapshot() == .idle)
        #expect(await control.workflow.snapshot().phase == .idle)
        #expect(await control.device.snapshot().phase != .succeeded)
        #expect(await fixture.transfer.calls == 0)
        try await fixture.coordinator.withFirmwareWorkflow { _ in }
    }

    /// `ota reconcile`.
    @Test
    func anExplicitReconcileReportsTheResultAsUnconfirmed() async throws {
        let fixture = AbortFixture(reportsEvidence: false)
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)
        // The page may already be showing the record as pending when the command arrives.
        await fixture.inspector.disconnect()
        #expect(await fixture.coordinator.refreshActivationStatus().phase == .outcomeUnknown)
        await fixture.inspector.reconnect()

        let response = await fixture.control().handler.handle(.init(id: UUID(), command: .reconcile))

        #expect(!response.ok)
        #expect(response.error?.message.contains("is unknown") == true)
        #expect(try await fixture.journal.load() == nil)
        #expect(await fixture.coordinator.snapshot() == .idle)
    }

    @Test
    func aRecordThatCannotBeArchivedStillBlocksInstallsAndSaysWhy() async throws {
        let fixture = AbortFixture(reportsEvidence: false)
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)
        // A file where the archive directory belongs: the record cannot be moved.
        let archive = fixture.directory.appendingPathComponent("Archived")
        try Data().write(to: archive)
        var cause = ""
        do { try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true) }
        catch { cause = error.localizedDescription }

        let snapshot = await fixture.coordinator.refreshActivationStatus()

        #expect(snapshot.failure?.requiresReconciliation == true)
        #expect(snapshot.failure?.diagnostic?.contains("could not be archived") == true)
        #expect(snapshot.failure?.diagnostic?.contains(cause) == true)
        #expect(snapshot.failure?.description.contains("unreadable") == false)
        // The next check says the same.
        #expect(await fixture.coordinator.refreshActivationStatus() == snapshot)
        #expect(try await fixture.journal.load() == fixture.record)
        await #expect(throws: ScreenFirmwareUpdateError.activationBlocked(.outcomeUnknown(fixture.record))) {
            try await fixture.coordinator.install(image: abortImage())
        }
    }

    /// Awaiting restart, self-verifying, unread, or read on another connection: the device may still answer.
    @Test(arguments: ["unread", "configured", "pending", "unreachable", "stale_binding"])
    func aRecordTheDeviceMayStillCheckIsKeptAndCannotBeEnded(_ fault: String) async throws {
        let fixture = AbortFixture(fault: fault, reportsEvidence: false)
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)
        if fault != "unread" { _ = await fixture.coordinator.refreshActivationStatus() }

        await #expect(throws: ScreenFirmwareActivationError.pendingActivationRequiresReconciliation(
            fixture.record.operationID)) {
            try await fixture.coordinator.resetFailedUpdate()
        }
        await #expect(throws: ScreenFirmwareUpdateError.activationBlocked(.outcomeUnknown(fixture.record))) {
            try await fixture.coordinator.install(image: abortImage())
        }

        #expect(try await fixture.journal.load() == fixture.record)
    }

    /// Missing evidence proves nothing until the device has settled, and a device that still reports slots can answer later.
    @Test(arguments: ["unreachable", "pending", "configured", "missing_health", "health", "factory", "staging"])
    func unsettledOrStillReportingDeviceKeepsTheUpdateUnconfirmed(_ fault: String) async throws {
        let fixture = AbortFixture(fault: fault, reportsEvidence: fault == "staging")
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)

        let snapshot = await fixture.coordinator.refreshActivationStatus()

        #expect(snapshot.phase == .outcomeUnknown)
        #expect(snapshot.failure?.requiresReconciliation == true)
        #expect(try await fixture.journal.load() == fixture.record)
        #expect(await fixture.transfer.calls == 0)
    }

    /// The journal as an App that installed a separate UI resource package wrote it.
    @Test
    func journalFromTheResourcePackageInstallerLoadsAndIsArchivedOnceTheDeviceIsRead() async throws {
        let fixture = AbortFixture(reportsEvidence: false)
        defer { fixture.remove() }
        let digest = String(repeating: "a1", count: 32)
        let legacy = Data("""
            {"formatVersion":2,"phase":"pending","record":{"operationID":"00000000-0000-4000-8000-000000000001",\
            "imageSHA256":"\(digest)","imageProjectName":"lvgl_demo_v9","imageVersion":"0.3.54","imageByteCount":700,\
            "targetPartition":"ota_1","createdAt":800000000,"bundle":{"bundleID":"\(digest)",\
            "resources":{"byteCount":512,"sha256":"\(digest)","schema":1,"packVersion":"1.1.0"},\
            "targetAssetsPartition":"ui_assets_1","originalRunningPartition":"ota_0",\
            "originalConfiguredPartition":"ota_0","originalELFSHA256":"\(digest)","appELFSHA256":"\(digest)",\
            "activationEndAttempted":true}}}
            """.utf8)
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try legacy.write(to: fixture.journalURL)

        let loaded = try #require(try await fixture.journal.load())
        #expect(loaded.imageVersion == "0.3.54")
        #expect(loaded.bundle?.activationEndAttempted == true)
        #expect(await fixture.coordinator.refreshActivationStatus() == .idle)

        #expect(try await fixture.journal.load() == nil)
        #expect(try fixture.archivedRecords() == [legacy])
    }

    /// The failure page tells an unreadable earlier record from a failed update by how this diagnostic starts.
    @Test
    func unreadableRecordIsReportedAsTheEarlierRecordNotAsThisUpdate() async throws {
        let fixture = AbortFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try Data("not a journal".utf8).write(to: fixture.journalURL)

        let snapshot = await fixture.coordinator.refreshActivationStatus()

        #expect(snapshot.phase == .failed)
        #expect(snapshot.failure?.diagnostic?.hasPrefix("activationJournalUnreadable(") == true)
    }

    /// A pure App record has no bundle transaction; when the device is still running in the original slot the conclusion is "not in effect" and it can be retried.
    @Test
    func appOnlyJournalResolvesAsNotApplied() async throws {
        let fixture = AbortFixture(fault: "app_only")
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(fixture.record)
        await #expect(throws: (any Error).self) { try await fixture.coordinator.reconcileCurrentDevice() }
        #expect(try await fixture.journal.load() == nil)
        #expect(await fixture.coordinator.snapshot().allowsImageSelection)
        #expect(await fixture.transfer.calls == 0)
    }
}

struct AbortFixture {
    let directory: URL
    let journalURL: URL
    let inspector: AbortInspector
    let journal: ScreenFirmwareActivationJournal
    let record: ScreenFirmwareActivationRecord
    let transfer: AbortTransfer
    let coordinator: ScreenFirmwareUpdateCoordinator

    init(fault: String = "", emptyTarget: Bool = false, reportsEvidence: Bool = true) {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sv-abort-\(UUID())")
        journalURL = directory.appendingPathComponent("activation.json")
        journal = ScreenFirmwareActivationJournal(fileURL: journalURL)
        let bundle = ScreenFirmwareBundleActivation(bundleID: String(repeating: "11", count: 32),
            resources: .init(byteCount: 512, sha256: String(repeating: "22", count: 32), schema: 1, packVersion: "1.1.0"),
            targetAssetsPartition: "ui_assets_1", originalRunningPartition: "ota_0", originalConfiguredPartition: "ota_0",
            originalELFSHA256: String(repeating: "33", count: 32), appELFSHA256: String(repeating: "44", count: 32),
            activationEndAttempted: fault == "attempted")
        record = ScreenFirmwareActivationRecord(operationID: UUID(), imageSHA256: String(repeating: "55", count: 32),
            imageProjectName: "lvgl_demo_v9", imageVersion: "0.3.54", imageByteCount: 700,
            targetPartition: "ota_1", createdAt: Date(), bundle: fault == "app_only" ? nil : bundle)

        func hash(_ name: String, _ value: String) -> String? {
            if fault == "missing_" + name { return nil }
            return fault == name ? String(repeating: "ff", count: 32) : value
        }
        let phases = ["none", "corrupt", "staging", "assets_verified", "app_prepared"]
        let slot = ScreenUIOTASlotObservation(slot: fault == "slot" ? "ota_0" : "ota_1",
            phase: emptyTarget ? "none" : phases.contains(fault) ? fault : "aborted",
            bundleID: emptyTarget ? nil : hash("bundle", bundle.bundleID),
            appSHA256: emptyTarget ? nil : hash("app_sha", record.imageSHA256),
            assetSHA256: emptyTarget ? nil : hash("asset_sha", bundle.resources.sha256),
            assetByteCount: emptyTarget ? 0 : fault == "asset_size" ? 511 : 512)
        let factory = fault == "factory"
        let observation = ScreenFirmwareDeviceObservation(bindingGeneration: .init(rawValue: 4),
            applicationName: factory ? "slashvibe_recovery" : fault == "missing_project" ? nil
                : fault == "project" ? "other" : "lvgl_demo_v9",
            version: "0.3.53", runningPartition: factory ? "factory" : fault == "running" ? "ota_1" : "ota_0",
            configuredPartition: factory ? "factory" : fault == "configured" ? "ota_1" : "ota_0",
            health: fault == "missing_health" ? nil : .init(state: fault == "health" ? "pending_verify" : "valid",
                pendingVerify: fault == "pending", otaActive: fault == "busy"),
            elfSHA256: hash("elf", bundle.originalELFSHA256), uiOTASlots: reportsEvidence ? [slot] : nil)
        let endpoint = DeviceEndpointSnapshot(
            descriptor: .init(logicalEndpointID: .init(rawValue: "primary-screen"), role: .screen),
            bindingGeneration: .init(rawValue: fault == "stale_binding" ? 5 : 4), status: .ready)
        transfer = AbortTransfer()
        inspector = AbortInspector(observation: fault == "unreachable" ? nil : observation)
        coordinator = ScreenFirmwareUpdateCoordinator(transfer: transfer, deviceInspector: inspector,
            activationJournal: journal, currentScreenEndpoint: { endpoint },
            activationReconciliationDelayNanoseconds: 1_000_000,
            sleep: { _ in })
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    /// The command socket in front of the same coordinator, as the composition builds it.
    func control() -> (handler: ScreenFirmwareUpdateControlHandler,
                       workflow: DeviceFirmwareWorkflowCoordinator,
                       device: DeviceFirmwareUpdateCoordinator) {
        let images = ESP32P4FirmwareImageInspector(policy: .init(
            maximumImageSize: ScreenFirmwareLayout.appMaximum, allowedProjectNames: ["lvgl_demo_v9"]))
        let engine = WorkflowEngineDouble()
        let device = DeviceFirmwareUpdateCoordinator(
            screen: coordinator, controller: engine, screenInspector: images,
            micInspector: TXRXFirmwareImageInspector(), provider: MicSessionDouble(), journal: MicJournalDouble(),
            lightQueries: LightQueriesDouble(), currentScreenEndpoint: { nil }, isVoiceBusy: { false })
        let workflow = DeviceFirmwareWorkflowCoordinator(
            device: device, screen: coordinator, controller: engine, display: engine)
        let handler = ScreenFirmwareUpdateControlHandler(
            coordinator: coordinator, deviceCoordinator: device, workflowCoordinator: workflow,
            imageInspector: images)
        return (handler, workflow, device)
    }

    func archivedRecords() throws -> [Data] {
        try FileManager.default.contentsOfDirectory(
            at: directory.appendingPathComponent("Archived"), includingPropertiesForKeys: nil
        ).map { try Data(contentsOf: $0) }
    }
}

actor AbortInspector: ScreenFirmwareDeviceInspector {
    /// `nil` = the device cannot be read.
    private var observation: ScreenFirmwareDeviceObservation?
    private let device: ScreenFirmwareDeviceObservation?
    init(observation: ScreenFirmwareDeviceObservation?) {
        self.observation = observation
        device = observation
    }
    func disconnect() { observation = nil }
    func reconnect() { observation = device }
    func queryRunningFirmwareVersion() throws -> String { throw ScreenFirmwareDeviceInspectionError.deviceNotReady }
    func inspectCurrentDevice() throws -> ScreenFirmwareDeviceObservation {
        guard let observation else { throw ScreenFirmwareDeviceInspectionError.deviceNotReady }
        return observation
    }
}

/// An install image for the refusal case; admission stops before its contents are read.
private func abortImage() -> ScreenFirmwareImageArtifact {
    ScreenFirmwareImageArtifact(metadata: .init(url: URL(fileURLWithPath: "/tmp/screen.bin"),
        displayName: "screen.bin", projectName: "lvgl_demo_v9", version: "0.3.55", buildDate: "Jan 1 2027",
        byteCount: 1, sha256: String(repeating: "66", count: 32), layoutSHA256: ScreenFirmwareLayout.sha256),
        contents: Data([0]))
}

actor AbortTransfer: ScreenFirmwareTransferPort {
    var calls = 0
    func prepare(image: ScreenFirmwareImageArtifact,
                 progress: @escaping @Sendable (ScreenFirmwareTransferProgress) async -> Void) async throws -> ScreenFirmwarePreparedTransfer {
        calls += 1
        throw ScreenFirmwareUpdateError.transferFailed("Reconciliation must not prepare a transfer")
    }
    func sendActivationEnd() async throws {
        calls += 1
        throw ScreenFirmwareUpdateError.transferFailed("Reconciliation must not send END")
    }
    func release() async { calls += 1 }
}
