import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure
import Testing

/// Records on disk that name no Screen, and what ending a record does to its file.
@Suite
struct ScreenFirmwareUnattributedRecordTests {
    /// Journals as Apps that recorded no Screen wrote them: one of an App image alone, and one of an App image installed
    /// with a separate UI resource package.
    @Test(.bug(id: "pending-update-answered-by-another-screen",
               "a record that names no Screen was concluded by, or restarted, whichever Screen was connected"),
          arguments: LegacyJournal.allCases)
    func aRecordNamingNoScreenIsKeptUnreadUntilTheUserEndsIt(_ legacy: LegacyJournal) async throws {
        let fixture = try RecordFixture(journal: legacy.contents)
        defer { fixture.remove() }

        for _ in 0..<2 {
            let snapshot = await fixture.coordinator.refreshActivationStatus()
            #expect(snapshot.failure?.keepsUnattributedRecord == true)
        }
        await #expect(throws: DeviceFirmwareUpdateError.recordNamesNoScreen) {
            try await fixture.coordinator.reconcileCurrentDevice()
        }
        await #expect(throws: (any Error).self) {
            try await fixture.coordinator.withFirmwareWorkflow { _ in }
        }
        #expect(await fixture.screen.inspections == 0)
        #expect(await fixture.screen.restarts == 0)
        #expect(try Data(contentsOf: fixture.journalURL) == legacy.contents)

        try await fixture.coordinator.resetFailedUpdate()

        #expect(try await fixture.journal.load() == nil)
        #expect(try fixture.archivedRecords() == [legacy.contents])
        #expect(await fixture.coordinator.snapshot() == .idle)
        try await fixture.coordinator.withFirmwareWorkflow { _ in }
    }

    @Test
    func aRecordThatCannotBeArchivedStillBlocksInstalls() async throws {
        let fixture = try RecordFixture(journal: LegacyJournal.appImage.contents)
        defer { fixture.remove() }
        // A file where the archive directory belongs: the record cannot be moved.
        try Data().write(to: fixture.directory.appendingPathComponent("Archived"))

        await #expect(throws: (any Error).self) { try await fixture.coordinator.resetFailedUpdate() }

        #expect(try Data(contentsOf: fixture.journalURL) == LegacyJournal.appImage.contents)
        await #expect(throws: (any Error).self) {
            try await fixture.coordinator.withFirmwareWorkflow { _ in }
        }
    }

    @Test
    func theUserCannotEndARecordDuringActiveMaintenance() async throws {
        let fixture = try RecordFixture(journal: LegacyJournal.appImage.contents)
        defer { fixture.remove() }
        try await fixture.coordinator.withPeripheralMaintenance(requiresResolvedActivation: false) {
            await #expect(throws: ScreenFirmwareUpdateError.installationAlreadyInProgress) {
                try await fixture.coordinator.resetFailedUpdate()
            }
        }
        #expect(try Data(contentsOf: fixture.journalURL) == LegacyJournal.appImage.contents)
    }

    /// The failure page tells an unreadable earlier record from a failed update by how this diagnostic starts.
    @Test
    func unreadableRecordIsReportedAsTheEarlierRecordNotAsThisUpdate() async throws {
        let fixture = try RecordFixture(journal: Data("not a journal".utf8))
        defer { fixture.remove() }

        let snapshot = await fixture.coordinator.refreshActivationStatus()

        #expect(snapshot.phase == .failed)
        #expect(snapshot.failure?.diagnostic?.hasPrefix("activationJournalUnreadable(") == true)
    }

    /// Diagnostics are copied into reports, and the identity is a USB serial.
    @Test
    func theFailureOfAnInstallBlockedByARecordDoesNotShowTheScreensIdentity() async throws {
        let fixture = try RecordFixture(journal: nil)
        defer { fixture.remove() }
        _ = try await fixture.journal.reserve(ScreenFirmwareActivationRecord(
            operationID: UUID(), imageSHA256: String(repeating: "55", count: 32), imageProjectName: "lvgl_demo_v9",
            imageVersion: "0.3.54", imageByteCount: 700, targetPartition: "ota_1", createdAt: Date(),
            screenIdentity: .init(rawValue: testScreenIdentity)))
        let image = ScreenFirmwareImageArtifact(metadata: .init(
            url: URL(fileURLWithPath: "/tmp/screen.bin"), displayName: "screen.bin", projectName: "lvgl_demo_v9",
            version: "0.3.55", buildDate: "Jan 1 2027", byteCount: 1, sha256: String(repeating: "66", count: 32),
            layoutSHA256: ScreenFirmwareLayout.sha256), contents: Data([0]))

        await #expect(throws: ScreenFirmwareUpdateError.self) { try await fixture.coordinator.install(image: image) }

        let diagnostic = try #require(await fixture.coordinator.snapshot().failure?.diagnostic)
        #expect(diagnostic.contains("0.3.54"))
        #expect(!diagnostic.contains(testScreenIdentity))
    }
}

enum LegacyJournal: CaseIterable, Sendable {
    case appImage, resourcePackage

    var contents: Data {
        let digest = String(repeating: "a1", count: 32)
        let bundle = self == .appImage ? "" : """
            ,"bundle":{"bundleID":"\(digest)",\
            "resources":{"byteCount":512,"sha256":"\(digest)","schema":1,"packVersion":"1.1.0"},\
            "targetAssetsPartition":"ui_assets_1","originalRunningPartition":"ota_0",\
            "originalConfiguredPartition":"ota_0","originalELFSHA256":"\(digest)","appELFSHA256":"\(digest)",\
            "activationEndAttempted":true}
            """
        return Data("""
            {"formatVersion":\(self == .appImage ? 1 : 2),"phase":"pending",\
            "record":{"operationID":"00000000-0000-4000-8000-000000000001",\
            "imageSHA256":"\(digest)","imageProjectName":"lvgl_demo_v9","imageVersion":"0.3.54","imageByteCount":700,\
            "targetPartition":"ota_1","createdAt":800000000\(bundle)}}
            """.utf8)
    }
}

/// The Screen update coordinator over a journal file, with a Screen connected that runs the image the legacy records name.
private struct RecordFixture {
    let directory: URL
    let journalURL: URL
    let journal: ScreenFirmwareActivationJournal
    let screen = UpdatedScreenDouble()
    let coordinator: ScreenFirmwareUpdateCoordinator

    init(journal contents: Data?) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sv-record-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        journalURL = directory.appendingPathComponent("activation.json")
        try contents?.write(to: journalURL)
        journal = ScreenFirmwareActivationJournal(fileURL: journalURL)
        let endpoint = DeviceEndpointSnapshot(
            descriptor: .init(logicalEndpointID: .init(rawValue: "primary-screen"),
                              deviceInstanceIdentity: .init(rawValue: testScreenIdentity), role: .screen),
            bindingGeneration: .init(rawValue: 4), status: .ready)
        coordinator = ScreenFirmwareUpdateCoordinator(
            transfer: UnusedScreenTransfer(), deviceInspector: screen, activationJournal: journal,
            currentScreenEndpoint: { endpoint }, physicalScreenState: { connectedScreen() },
            restartDevice: { [screen] _ in await screen.restart() }, sleep: { _ in })
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func archivedRecords() throws -> [Data] {
        try FileManager.default.contentsOfDirectory(
            at: directory.appendingPathComponent("Archived"), includingPropertiesForKeys: nil
        ).map { try Data(contentsOf: $0) }
    }
}

private actor UpdatedScreenDouble: ScreenFirmwareDeviceInspector {
    private(set) var inspections = 0
    private(set) var restarts = 0

    func restart() { restarts += 1 }

    func queryRunningFirmwareVersion() throws -> String { throw ScreenFirmwareDeviceInspectionError.deviceNotReady }

    func inspectCurrentDevice() -> ScreenFirmwareDeviceObservation {
        inspections += 1
        return ScreenFirmwareDeviceObservation(
            bindingGeneration: .init(rawValue: 4), applicationName: "lvgl_demo_v9", version: "0.3.54",
            runningPartition: "ota_1", configuredPartition: "ota_1",
            health: .init(state: "valid", pendingVerify: false), elfSHA256: String(repeating: "a1", count: 32))
    }
}
