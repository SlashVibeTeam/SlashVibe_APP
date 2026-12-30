import Foundation
import Testing
import SlashVibeDomain
@testable import SlashVibeInfrastructure

/// Multi-store-root ingress (subscription shape forks; the official `Claude` and custom-3p `Claude-3p` coexist):
/// one owner per candidate root, manifest streams consumed per source; the GUI-only session (no transcript) reverse lookup
/// reads all roots — a session in root B gets a card when root A has no record of it, and of two copies the newer one describes it.
@Suite struct ClaudeTranscriptIngressMultiStoreTests {

    private static let now = Date(timeIntervalSince1970: 1_783_000_000)
    private static let sessionA = "aaaa0000-0000-0000-0000-000000000001"
    private static let sessionB = "bbbb0000-0000-0000-0000-000000000002"

    @Test
    func guiOnlySessionsFromBothRootsAreDiscovered() async throws {
        let unique = UUID().uuidString.prefix(6)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sv-multistore-\(unique)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeA = root.appendingPathComponent("store-a", isDirectory: true)
        let storeB = root.appendingPathComponent("store-b", isDirectory: true)
        let projects = root.appendingPathComponent("projects", isDirectory: true)
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        for dir in [storeA, storeB, projects, sessions] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // GUI-only entry: cwd points to a nonexistent project directory, so recordPath cannot be derived.
        try Self.writeGuiEntry(store: storeA, cliSessionID: Self.sessionA)
        try Self.writeGuiEntry(store: storeB, cliSessionID: Self.sessionB)

        let ownerA = ClaudeGUISessionStoreOwner(
            directoryURL: storeA, projectsRootURL: projects)
        let ownerB = ClaudeGUISessionStoreOwner(
            directoryURL: storeB, projectsRootURL: projects)
        let registry = ClaudeSessionRegistryOwner(
            directoryURL: sessions, projectsRootURL: projects, livePIDs: { [] })
        let ingress = ClaudeTranscriptIngress(
            guiManifests: [ownerA, ownerB],
            registryManifest: registry,
            tailPool: FileTailPool(),
            reachability: ReachabilityDetectorStubs.claude(livePIDs: [6001], guiRunning: true),
            clock: { Self.now }
        )
        await ingress.activate()
        await ownerA.activate()
        await ownerB.activate()
        await registry.activate()
        defer {
            Task {
                await ingress.shutdown()
                await ownerA.shutdown()
                await ownerB.shutdown()
                await registry.shutdown()
            }
        }

        let recorder = ClaudeIngressBatchRecorder()
        let consumer = Task {
            for await batch in await ingress.batches {
                await recorder.record(batch)
            }
        }
        defer { consumer.cancel() }

        await ownerA.reconcile()
        await ownerB.reconcile()
        let idA = SessionID(product: .claudeCode, productSessionID: Self.sessionA)
        let idB = SessionID(product: .claudeCode, productSessionID: Self.sessionB)
        await eventuallyHolds("the sessions of both roots reach the ingress") {
            let flat = await recorder.all().flatMap { $0 }
            return flat.contains { $0.sessionID == idA } && flat.contains { $0.sessionID == idB }
        }
    }

    @Test(.bug(id: "claude-unavailable-root-still-describes-session"))
    func aCardFollowsTheTitleAndWorkingDirectoryOfTheNewestReadableCopy() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sv-multistore-\(UUID().uuidString.prefix(6))", isDirectory: true)
            .resolvingSymlinksInPath()
        let storeA = root.appendingPathComponent("store-a", isDirectory: true)
        let storeB = root.appendingPathComponent("store-b", isDirectory: true)
        try Self.writeGuiEntry(
            store: storeA, cliSessionID: Self.sessionA, title: "Old copy", cwd: "/tmp/older",
            lastActivityAt: Self.now.addingTimeInterval(-60))
        try Self.writeGuiEntry(store: storeB, cliSessionID: Self.sessionA, title: "Newer copy", cwd: "/tmp/newer")
        let projects = root.appendingPathComponent("projects", isDirectory: true)
        let ownerA = ClaudeGUISessionStoreOwner(directoryURL: storeA, projectsRootURL: projects, watcherLatency: 3_600)
        let ownerB = ClaudeGUISessionStoreOwner(directoryURL: storeB, projectsRootURL: projects, watcherLatency: 3_600)
        let registry = ClaudeSessionRegistryOwner(
            directoryURL: root.appendingPathComponent("sessions", isDirectory: true), projectsRootURL: projects,
            livePIDs: { [] })
        let ingress = ClaudeTranscriptIngress(
            guiManifests: [ownerA, ownerB],
            registryManifest: registry,
            tailPool: FileTailPool(),
            reachability: ReachabilityDetectorStubs.claude(livePIDs: [], guiRunning: true),
            clock: { Self.now }
        )
        defer {
            Task {
                await ingress.shutdown()
                await ownerA.shutdown()
                await ownerB.shutdown()
                await registry.shutdown()
            }
        }
        // Both lists are read before the ingress subscribes, so each replay finds the other root's copy.
        await ownerA.activate()
        await ownerB.activate()
        await eventuallyHolds("the store's snapshot port is read") { await ownerA.guiSnapshot().isRead }
        await eventuallyHolds("the store's snapshot port is read") { await ownerB.guiSnapshot().isRead }

        let recorder = ClaudeIngressBatchRecorder()
        let consumer = Task {
            for await batch in await ingress.batches {
                await recorder.record(batch)
            }
        }
        defer { consumer.cancel() }
        await ingress.activate()

        @Sendable func descriptors() async -> [SessionDescriptorObservation] {
            await recorder.all().flatMap { $0 }.compactMap { observation -> SessionDescriptorObservation? in
                guard case .session(.descriptor(let descriptor)) = observation.payload else { return nil }
                return descriptor
            }
        }
        let newer = SessionDescriptorObservation(title: "Newer copy", workingDirectory: "/tmp/newer")
        let older = SessionDescriptorObservation(title: "Old copy", workingDirectory: "/tmp/older")
        try #require(await eventuallyHolds("the card is described") { await descriptors().isEmpty == false })
        #expect(await descriptors() == [newer])

        let offline = root.appendingPathComponent("offline", isDirectory: true)
        try FileManager.default.moveItem(at: storeB, to: offline)
        await ownerB.reconcile()
        await ownerA.reconcile()
        try #require(await eventuallyHolds("the card uses the remaining store") { await descriptors().last == older })

        try FileManager.default.moveItem(at: offline, to: storeB)
        await ownerB.reconcile()
        await eventuallyHolds("the card returns to the newer store") { await descriptors().last == newer }
    }

    private static func writeGuiEntry(
        store: URL, cliSessionID: String, title: String? = nil, cwd: String = "/tmp/nonexistent-proj",
        lastActivityAt: Date = ClaudeTranscriptIngressMultiStoreTests.now
    ) throws {
        let orgDir = store.appendingPathComponent("account-uuid", isDirectory: true)
            .appendingPathComponent("org-uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        var entry: [String: Any] = [
            "sessionId": "local_\(cliSessionID)",
            "cliSessionId": cliSessionID,
            "cwd": cwd,
            "isArchived": false,
            "lastActivityAt": lastActivityAt.timeIntervalSince1970 * 1_000,
        ]
        entry["title"] = title
        try Data(JSONSerialization.data(withJSONObject: entry))
            .write(to: orgDir.appendingPathComponent("local_\(cliSessionID).json"))
    }
}
