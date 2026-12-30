import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeInfrastructure
import Testing

/// GUI store source (design/read-layer.md section "Unified read layer"): manifest snapshot stream. Cold-start batch, TTL re-projection
/// (idempotent repeated delivery = the carrier for consumers to re-evaluate gates),
/// FSEvents file-event driving, transcript path derivation.
@Suite struct ClaudeGUISessionStoreOwnerTests {

    private let root: URL
    private let storeDir: URL
    private let projectsRoot: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sv-guisrc-\(UUID().uuidString.prefix(6))", isDirectory: true)
            .resolvingSymlinksInPath()
        storeDir = root.appendingPathComponent("gui-store", isDirectory: true)
        projectsRoot = root.appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
    }

    @discardableResult
    private func writeGuiEntry(
        cliSessionID: String,
        lastActivityAt: Date? = nil,
        isArchived: Bool = false,
        cwd: String = "/tmp/proj",
        in store: URL? = nil,
        account: String = "account-uuid",
        fileID: String? = nil,
        sessionID: String? = nil,
        modifiedAt: Date? = nil
    ) throws -> URL {
        let fileID = fileID ?? cliSessionID
        let orgDir = (store ?? storeDir)
            .appendingPathComponent(account, isDirectory: true)
            .appendingPathComponent("org-uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        var entry: [String: Any] = [
            "sessionId": sessionID ?? "local_\(fileID)",
            "cliSessionId": cliSessionID,
            "title": "Session \(cliSessionID.prefix(4))",
            "cwd": cwd,
            "isArchived": isArchived,
        ]
        if let lastActivityAt {
            entry["lastActivityAt"] = lastActivityAt.timeIntervalSince1970 * 1_000
        }
        let url = orgDir.appendingPathComponent("local_\(fileID).json")
        try Data(try JSONSerialization.data(withJSONObject: entry)).write(to: url)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
        return url
    }

    /// `count` sessions `manifest-00`…, a minute apart, the first the newest.
    private func writeNewerEntries(_ count: Int, before newest: Date) throws {
        for index in 0..<count {
            try writeGuiEntry(
                cliSessionID: String(format: "manifest-%02d", index),
                lastActivityAt: newest.addingTimeInterval(TimeInterval(-index * 60)))
        }
    }

    private func readSource(watcherLatency: TimeInterval = 0.5) async -> ClaudeGUISessionStoreOwner {
        let source = ClaudeGUISessionStoreOwner(
            directoryURL: storeDir, projectsRootURL: projectsRoot, watcherLatency: watcherLatency)
        await source.activate()
        await eventuallyHolds("the store's snapshot port is read") { await source.guiSnapshot().isRead }
        return source
    }

    private func lookUp(_ cliSessionID: String, in owners: ClaudeGUISessionStoreOwner...) async
        -> ClaudeGUISessionStoreOwner.SessionLookup {
        await ClaudeGUISessionStoreOwner.lookUpSession(cliSessionID: cliSessionID, in: owners)
    }

    @Test
    func guiSnapshotReturnsFullSetWithTheReadOutcomeAfterColdStart() async throws {
        // Snapshot port (the read surface of liveness / anchors / jump): the full set of entries (including archived, filtered by
        // the consumer) with how the read ended; before cold-start reconciliation the read is `notRead`; a missing store reads `missing`.
        try writeGuiEntry(cliSessionID: "snap-1")
        try writeGuiEntry(cliSessionID: "snap-archived", isArchived: true)
        let source = ClaudeGUISessionStoreOwner(
            directoryURL: storeDir, projectsRootURL: projectsRoot)
        defer { Task { await source.shutdown() } }

        let before = await source.guiSnapshot()
        #expect(before == .notRead)

        await source.activate()
        await eventuallyHolds("the store's snapshot port is read") { await source.guiSnapshot().isRead }
        let snapshot = await source.guiSnapshot()
        #expect(snapshot.isRead)
        let keys = Set((snapshot.value ?? []).map(\.cliSessionID))
        #expect(keys == ["snap-1", "snap-archived"])

        // Store missing (directory missing).
        let missing = ClaudeGUISessionStoreOwner(
            directoryURL: root.appendingPathComponent("no-such-store"),
            projectsRootURL: projectsRoot)
        defer { Task { await missing.shutdown() } }
        await missing.activate()
        await eventuallyHolds("the store has been read once") { await missing.guiSnapshot() != .notRead }
        #expect(await missing.guiSnapshot() == .missing)
    }

    @Test
    func aLookupNamesWhyASessionCannotBeOpened() async throws {
        try writeGuiEntry(cliSessionID: "fire-1")
        try writeGuiEntry(cliSessionID: "fire-archived", isArchived: true)
        try writeGuiEntry(cliSessionID: "fire-unprefixed", sessionID: "no-prefix")
        let source = ClaudeGUISessionStoreOwner(directoryURL: storeDir, projectsRootURL: projectsRoot)
        defer { Task { await source.shutdown() } }
        #expect(await lookUp("fire-1", in: source) == .listUnavailable(reason: "not read yet"))

        await source.activate()
        await eventuallyHolds("the store's snapshot port is read") { await source.guiSnapshot().isRead }
        #expect(await lookUp("fire-1", in: source) == .found(guiSessionID: "fire-1"))
        #expect(await lookUp("fire-archived", in: source) == .archived)
        #expect(await lookUp("fire-unlisted", in: source) == .notListed)
        #expect(await lookUp("fire-unprefixed", in: source) == .unprefixedSessionID)
    }

    @Test
    func aLookupTellsAMissingListFromOneThatCannotBeRead() async throws {
        let lockedDir = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDir.path) }
        let missing = ClaudeGUISessionStoreOwner(
            directoryURL: root.appendingPathComponent("never-used"), projectsRootURL: projectsRoot)
        let locked = ClaudeGUISessionStoreOwner(directoryURL: lockedDir, projectsRootURL: projectsRoot)
        defer {
            Task { await missing.shutdown() }
            Task { await locked.shutdown() }
        }
        await missing.activate()
        await locked.activate()
        await eventuallyHolds("the store has been read once") { await missing.guiSnapshot() != .notRead }
        await eventuallyHolds("the store has been read once") { await locked.guiSnapshot() != .notRead }

        #expect(await lookUp("any", in: missing) == .listUnavailable(reason: "missing"))
        let unreadable = await lookUp("any", in: missing, locked)
        guard case .listUnavailable(let reason) = unreadable, reason.hasPrefix("unreadable: ") else {
            Issue.record("a list that cannot be listed is reported as unreadable, got \(unreadable)")
            return
        }
    }

    @Test
    func aLiveCopyInASecondRootIsOpenedOverAnOlderArchivedCopyInTheFirst() async throws {
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        let secondDir = root.appendingPathComponent("gui-store-3p", isDirectory: true)
        try writeGuiEntry(
            cliSessionID: "in-both", lastActivityAt: base.addingTimeInterval(-60), isArchived: true,
            sessionID: "local_old")
        try writeGuiEntry(cliSessionID: "in-both", lastActivityAt: base, in: secondDir, sessionID: "local_live")
        let first = await readSource()
        let second = ClaudeGUISessionStoreOwner(directoryURL: secondDir, projectsRootURL: projectsRoot)
        defer {
            Task { await first.shutdown() }
            Task { await second.shutdown() }
        }
        await second.activate()
        await eventuallyHolds("the store's snapshot port is read") { await second.guiSnapshot().isRead }

        #expect(await lookUp("in-both", in: first, second) == .found(guiSessionID: "live"))
        #expect(await lookUp("in-both", in: second, first) == .found(guiSessionID: "live"))
    }

    @Test(.bug(id: "claude-unavailable-root-still-describes-session"))
    func theCardAndTheJumpFollowTheNewestReadableStoreAsItLeavesAndReturns() async throws {
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        let secondary = root.appendingPathComponent("second-store", isDirectory: true)
        let offline = root.appendingPathComponent("offline", isDirectory: true)
        try writeGuiEntry(
            cliSessionID: "in-both", lastActivityAt: base.addingTimeInterval(-60),
            cwd: "/tmp/older", sessionID: "local_older")
        try writeGuiEntry(
            cliSessionID: "in-both", lastActivityAt: base,
            cwd: "/tmp/newer", in: secondary, sessionID: "local_newer")
        let first = await readSource(watcherLatency: 3_600)
        let second = ClaudeGUISessionStoreOwner(
            directoryURL: secondary, projectsRootURL: projectsRoot, watcherLatency: 3_600)
        defer {
            Task { await first.shutdown() }
            Task { await second.shutdown() }
        }
        await second.activate()
        try #require(await eventuallyHolds("both roots are available") { await second.guiSnapshot().isRead })

        func checkSource(_ name: String) async {
            #expect(await lookUp("in-both", in: first, second) == .found(guiSessionID: name))
            let entry = await ClaudeGUISessionStoreOwner.guiSessionEntry(forCliSessionID: "in-both", in: [first, second])
            #expect(entry?.sessionID == "local_\(name)")
            #expect(entry?.cwd == "/tmp/\(name)")
        }

        await checkSource("newer")
        try FileManager.default.moveItem(at: secondary, to: offline)
        await second.reconcile()
        try #require(await second.guiSnapshot() == .missing)
        await checkSource("older")

        try FileManager.default.moveItem(at: offline, to: secondary)
        await second.reconcile()
        await checkSource("newer")
    }

    @Test
    func aSessionArchivedInOneAccountFolderStaysArchivedAfterAFullRead() async throws {
        // Equal activity, the archived copy written later. One session has it in the first folder and one in the second, so the
        // outcome cannot rest on the order in which the folders are listed.
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        for (session, archivedIn, staleIn) in [("kept-a", "account-a", "account-b"), ("kept-b", "account-b", "account-a")] {
            try writeGuiEntry(
                cliSessionID: session, lastActivityAt: base, account: staleIn, modifiedAt: base)
            try writeGuiEntry(
                cliSessionID: session, lastActivityAt: base, isArchived: true, account: archivedIn,
                modifiedAt: base.addingTimeInterval(60))
        }
        let source = await readSource()
        defer { Task { await source.shutdown() } }
        await source.reconcile()

        #expect(await lookUp("kept-a", in: source) == .archived)
        #expect(await lookUp("kept-b", in: source) == .archived)
    }

    @Test(.bug(id: "claude-open-beyond-manifest-bound", "A listed session older than the newest entries could not be opened"))
    func aListedSessionOlderThanTheNewestEntriesCanStillBeOpened() async throws {
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        try writeNewerEntries(AgentMonitorConstants.manifestLimit + 1, before: base)
        try writeGuiEntry(cliSessionID: "older-live", lastActivityAt: base.addingTimeInterval(-86_400))
        let source = await readSource()
        defer { Task { await source.shutdown() } }

        #expect(await lookUp("older-live", in: source) == .found(guiSessionID: "older-live"))
    }

    @Test(.bug(id: "claude-open-beyond-manifest-bound", "A live card older than the newest entries lost its liveness and target"))
    func aCardOlderThanTheNewestEntriesStaysAliveAndKeepsItsDesktopTarget() async throws {
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        try writeNewerEntries(AgentMonitorConstants.manifestLimit + 1, before: base)
        try writeGuiEntry(cliSessionID: "older-live", lastActivityAt: base.addingTimeInterval(-86_400))
        let source = await readSource()
        defer { Task { await source.shutdown() } }
        let reachability = ClaudeReachabilityDetector(
            processDetector: ClaudeProcessDetector(runExecutable: { _, _ in "" }),
            appRunning: MutableAppRunning(true),
            registrySnapshot: { .read([]) },
            guiSnapshot: { await ClaudeGUISessionStoreOwner.union(of: [source]) }
        )
        let sessionID = SessionID(product: .claudeCode, productSessionID: "older-live")

        let probed = await reachability.probe([
            LivenessProbeTarget(sessionID: sessionID, recordURL: projectsRoot.appendingPathComponent("older-live.jsonl"))
        ])
        #expect(probed.map(\.liveness) == [.alive(
            AgentProcessIdentity(pid: 1000, launchTime: nil, kind: .guiApp), reliability: .authoritative)])
        #expect(await ClaudeTerminalAnchorResolver(reachability: reachability).anchor(for: sessionID)
            == .application(.claudeDesktopSession(sessionID: "older-live")))
    }

    @Test
    func ofTwoListFilesForOneSessionTheNewerOneIsOpenedAndDeliveredOnce() async throws {
        // With as many sessions as the bound, a second file of one of them must not push the oldest session out.
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        try writeGuiEntry(cliSessionID: "twice", lastActivityAt: base, fileID: "newer")
        try writeGuiEntry(cliSessionID: "twice", lastActivityAt: base.addingTimeInterval(-1), fileID: "stale")
        try writeNewerEntries(AgentMonitorConstants.manifestLimit - 1, before: base.addingTimeInterval(-60))
        let source = ClaudeGUISessionStoreOwner(directoryURL: storeDir, projectsRootURL: projectsRoot)
        let coldStart = await source.makeEntriesStream()
        await source.activate()
        await eventuallyHolds("the store's snapshot port is read") { await source.guiSnapshot().isRead }

        #expect(await lookUp("twice", in: source) == .found(guiSessionID: "newer"))
        await source.shutdown()
        let delivered = await Self.sessionKeys(of: coldStart)
        #expect(delivered.count == AgentMonitorConstants.manifestLimit)
        #expect(Set(delivered).count == AgentMonitorConstants.manifestLimit)
    }

    @Test
    func aChangeToTheOlderFileOfASessionDoesNotReplaceTheNewerOne() async throws {
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        try writeGuiEntry(cliSessionID: "twice", lastActivityAt: base, fileID: "newer")
        let source = await readSource()
        defer { Task { await source.shutdown() } }
        let entries = EntryRecorder()
        await entries.start(source: source)

        try writeGuiEntry(cliSessionID: "twice", lastActivityAt: base.addingTimeInterval(-1), fileID: "stale")
        try writeGuiEntry(cliSessionID: "written-after", lastActivityAt: base)
        await eventuallyHolds("the later file reaches the manifest stream") {
            await entries.snapshot().contains { $0.sessionID.productSessionID == "written-after" }
        }

        #expect(await lookUp("twice", in: source) == .found(guiSessionID: "newer"))
    }

    @Test
    func anEarlierWrittenCopyAppearingDoesNotUnarchiveASession() async throws {
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        try writeGuiEntry(
            cliSessionID: "kept", lastActivityAt: base, isArchived: true, fileID: "archived", modifiedAt: base)
        let source = await readSource()
        defer { Task { await source.shutdown() } }
        let entries = EntryRecorder()
        await entries.start(source: source)

        // Moved in, so that the file arrives with its earlier modification date.
        let staged = try writeGuiEntry(
            cliSessionID: "kept", lastActivityAt: base, in: root.appendingPathComponent("staging", isDirectory: true),
            fileID: "earlier", modifiedAt: base.addingTimeInterval(-60))
        try FileManager.default.moveItem(
            at: staged, to: storeDir.appendingPathComponent("account-uuid/org-uuid/local_earlier.json"))
        try writeGuiEntry(cliSessionID: "written-after", lastActivityAt: base)
        await eventuallyHolds("the later file reaches the manifest stream") {
            await entries.snapshot().contains { $0.sessionID.productSessionID == "written-after" }
        }

        #expect(await lookUp("kept", in: source) == .archived)
    }

    @Test
    func unionOfRootsKeepsTheNewestEntryOfASessionAndIsReadWhenAnyRootIs() async throws {
        // The store forks by subscription form, so the roots are read as one list: of a session that two roots list, the newer
        // copy is taken, and one read root makes the whole read (design/agents/claude.md "Perception"). With no root read, the first
        // state other than `missing` says why.
        let thirdPartyDir = root.appendingPathComponent("gui-store-3p", isDirectory: true)
        try FileManager.default.createDirectory(at: thirdPartyDir, withIntermediateDirectories: true)
        try writeGuiEntry(cliSessionID: "listed-in-both", lastActivityAt: Date().addingTimeInterval(-20))
        try writeGuiEntry(cliSessionID: "official-only", lastActivityAt: Date().addingTimeInterval(-10))
        try writeGuiEntry(
            cliSessionID: "listed-in-both", lastActivityAt: Date(), in: thirdPartyDir, sessionID: "local_newer")
        try writeGuiEntry(cliSessionID: "third-party-only", in: thirdPartyDir)
        let lockedDir = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let official = ClaudeGUISessionStoreOwner(directoryURL: storeDir, projectsRootURL: projectsRoot)
        let thirdParty = ClaudeGUISessionStoreOwner(directoryURL: thirdPartyDir, projectsRootURL: projectsRoot)
        let neverUsed = ClaudeGUISessionStoreOwner(
            directoryURL: root.appendingPathComponent("never-used", isDirectory: true), projectsRootURL: projectsRoot)
        let locked = ClaudeGUISessionStoreOwner(directoryURL: lockedDir, projectsRootURL: projectsRoot)
        defer {
            Task { await official.shutdown() }
            Task { await thirdParty.shutdown() }
            Task { await neverUsed.shutdown() }
            Task { await locked.shutdown() }
        }
        // A list directory that is there and cannot be listed.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDir.path) }
        await official.activate()
        await thirdParty.activate()
        await neverUsed.activate()
        await locked.activate()
        await eventuallyHolds("the store's snapshot port is read") { await official.guiSnapshot().isRead }
        await eventuallyHolds("the store's snapshot port is read") { await thirdParty.guiSnapshot().isRead }
        await eventuallyHolds("the store has been read once") { await neverUsed.guiSnapshot() != .notRead }
        await eventuallyHolds("the store has been read once") { await locked.guiSnapshot() != .notRead }

        let union = await ClaudeGUISessionStoreOwner.union(of: [official, thirdParty])
        #expect(union.isRead)
        let ids = (union.value ?? []).map(\.cliSessionID).sorted()
        #expect(ids == ["listed-in-both", "official-only", "third-party-only"])
        #expect(union.value?.first { $0.cliSessionID == "listed-in-both" }?.sessionID == "local_newer")

        let oneReadable = await ClaudeGUISessionStoreOwner.union(of: [neverUsed, thirdParty])
        #expect(oneReadable.isRead)
        #expect((oneReadable.value ?? []).map(\.cliSessionID).sorted() == ["listed-in-both", "third-party-only"])

        #expect(await ClaudeGUISessionStoreOwner.union(of: [neverUsed]) == .missing)
        let noneRead = await ClaudeGUISessionStoreOwner.union(of: [neverUsed, locked])
        guard case .unreadable = noneRead else {
            Issue.record("roots with one unreadable list and none read are unreadable, got \(noneRead)")
            return
        }
    }

    @Test
    func coldStartDeliversEntriesIncludingArchivedAndDerivesRecordPath() async throws {
        // Archiving is the only removal signal: entries including archived ones must be delivered (consumer filters).
        try writeGuiEntry(cliSessionID: "with-transcript")
        try writeGuiEntry(cliSessionID: "archived-one", isArchived: true)
        try writeGuiEntry(cliSessionID: "gui-only-one", cwd: "/nonexistent-dir")
        // The transcript exists only for the first session (cwd /tmp/proj → munge -tmp-proj).
        let dir = projectsRoot.appendingPathComponent("-tmp-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(
            to: dir.appendingPathComponent("with-transcript.jsonl"))

        let source = ClaudeGUISessionStoreOwner(
            directoryURL: storeDir, projectsRootURL: projectsRoot)
        defer { Task { await source.shutdown() } }
        let entries = EntryRecorder()
        await entries.start(source: source)
        await source.activate()

        let got = await eventuallyHolds("the cold start delivers three entries without an activity time") {
            let delivered = await entries.snapshot()
            return delivered.count >= 3 && delivered.allSatisfy { $0.lastActivityAt == nil }
        }
        let snapshot = await entries.snapshot()
        #expect(got, "Cold start should deliver 3 entries, actual \(snapshot)")

        let byKey = Dictionary(
            await entries.snapshot().map { ($0.sessionID.productSessionID, $0) },
            uniquingKeysWith: { _, last in last })
        #expect(byKey["with-transcript"]?.recordPath
            == dir.appendingPathComponent("with-transcript.jsonl"))
        #expect(byKey["with-transcript"]?.isArchived == false)
        #expect(byKey["with-transcript"]?.title == "Session with")
        #expect(byKey["archived-one"]?.isArchived == true)
        #expect(byKey["gui-only-one"]?.recordPath == nil)   // no transcript → nil
    }

    @Test
    func ttlReconcileRedeliversUnchangedEntries() async throws {
        // Idempotent repeated delivery is by design: consumers use it to re-evaluate gates (a GUI opened later supplements discovery).
        try writeGuiEntry(cliSessionID: "stable-1")
        let source = ClaudeGUISessionStoreOwner(
            directoryURL: storeDir, projectsRootURL: projectsRoot)
        defer { Task { await source.shutdown() } }
        let entries = EntryRecorder()
        await entries.start(source: source)

        await source.activate()
        await eventuallyHolds { await entries.snapshot().isEmpty == false }
        await entries.reset()

        await source.reconcile()
        await eventuallyHolds("TTL reconciliation re-projects unchanged entries") {
            await entries.snapshot().isEmpty == false
        }
    }

    @Test
    func fseventsDeliversNewFilePromptly() async throws {
        // FSEvents real link (latency 0.5s + scheduling margin): a newly written local_*.json should
        // reach the manifest stream within seconds, without waiting for the TTL.
        let source = ClaudeGUISessionStoreOwner(
            directoryURL: storeDir, projectsRootURL: projectsRoot)
        defer { Task { await source.shutdown() } }
        let entries = EntryRecorder()
        await entries.start(source: source)
        await source.activate()

        try writeGuiEntry(cliSessionID: "fsevent-1")
        await eventuallyHolds("the new entry reaches the manifest stream") {
            await entries.snapshot().contains { $0.sessionID.productSessionID == "fsevent-1" }
        }
    }

    @Test
    func unavailableStoreDeliversNothing() async throws {
        let source = ClaudeGUISessionStoreOwner(
            directoryURL: root.appendingPathComponent("missing-store"),
            projectsRootURL: projectsRoot)
        defer { Task { await source.shutdown() } }
        let entries = EntryRecorder()
        await entries.start(source: source)
        await source.activate()
        await source.reconcile()

        #expect(await entries.snapshot().isEmpty)
    }

    // MARK: - Recorders (one consumer per stream)

    actor EntryRecorder {
        private var values: [SessionManifestEntry] = []
        private var pump: Task<Void, Never>?

        func start(source: ClaudeGUISessionStoreOwner) async {
            guard pump == nil else { return }
            let stream = await source.makeEntriesStream()
            pump = Task { [weak self] in
                for await entry in stream {
                    await self?.record(entry)
                }
            }
        }

        private func record(_ entry: SessionManifestEntry) {
            values.append(entry)
        }

        func snapshot() -> [SessionManifestEntry] {
            values
        }

        func reset() {
            values = []
        }
    }

    @Test(.bug(id: "claude-older-conversation-beyond-manifest-bound", "A change to an older conversation reached no consumer"))
    func aFullReadDeliversAChangedOlderEntryOnceAndAnUnchangedOneNotAtAll() async throws {
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        let older = base.addingTimeInterval(-86_400)
        try writeNewerEntries(AgentMonitorConstants.manifestLimit, before: base)
        try writeGuiEntry(cliSessionID: "older-changed", lastActivityAt: older)
        try writeGuiEntry(cliSessionID: "older-same", lastActivityAt: older)
        let source = ClaudeGUISessionStoreOwner(directoryURL: storeDir, projectsRootURL: projectsRoot)
        let delivered = await source.makeEntriesStream()
        await source.activate()
        await eventuallyHolds("the store's snapshot port is read") { await source.guiSnapshot().isRead }

        try writeGuiEntry(cliSessionID: "older-changed", lastActivityAt: older, isArchived: true)
        await source.reconcile()
        await source.reconcile()
        // Shut down before the file event of that write is due, so that only the full reads deliver.
        await source.shutdown()

        let keys = await Self.sessionKeys(of: delivered)
        #expect(keys.filter { $0 == "older-changed" }.count == 1)
        #expect(!keys.contains("older-same"))
    }

    @Test
    func sessionsAppearingTogetherInAListReadEmptyAllReachTheStream() async throws {
        // A latency longer than the test keeps file events out, so that only the full read delivers.
        let source = await readSource(watcherLatency: 3_600)
        let delivered = await source.makeEntriesStream()

        let count = AgentMonitorConstants.manifestLimit + 2
        try writeNewerEntries(count, before: Date(timeIntervalSince1970: 1_783_000_000))
        await source.reconcile()
        await source.shutdown()

        #expect(await Self.sessionKeys(of: delivered) == (0..<count).map { String(format: "manifest-%02d", $0) })
    }

    @Test
    func aChangeToAnOlderSessionIsDeliveredAfterTheListCouldNotBeRead() async throws {
        let base = Date(timeIntervalSince1970: 1_783_000_000)
        let older = base.addingTimeInterval(-86_400)
        try writeNewerEntries(AgentMonitorConstants.manifestLimit, before: base)
        try writeGuiEntry(cliSessionID: "older-changed", lastActivityAt: older)
        let source = await readSource(watcherLatency: 3_600)
        let delivered = await source.makeEntriesStream()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storeDir.path) }

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: storeDir.path)
        await source.reconcile()
        #expect(await source.guiSnapshot().isRead == false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storeDir.path)
        try writeGuiEntry(cliSessionID: "older-changed", lastActivityAt: older, isArchived: true)
        await source.reconcile()
        await source.shutdown()

        #expect(await Self.sessionKeys(of: delivered).filter { $0 == "older-changed" }.count == 1)
    }

    /// The session ids a finished stream delivered, in delivery order.
    private static func sessionKeys(of stream: AsyncStream<SessionManifestEntry>) async -> [String] {
        var keys: [String] = []
        for await entry in stream {
            keys.append(entry.sessionID.productSessionID)
        }
        return keys
    }

    @Test
    func theStreamDeliversOnlyTheNewestEntriesWhileTheSnapshotHoldsTheWholeList() async throws {
        // The bound is on delivery, by activity time descending (Domain constant): the cold start and the replay of a later
        // subscription carry the newest N, and the snapshot port carries every entry of the list.
        let limit = AgentMonitorConstants.manifestLimit
        try writeNewerEntries(limit + 2, before: Date(timeIntervalSince1970: 1_783_000_000))
        let source = ClaudeGUISessionStoreOwner(
            directoryURL: storeDir, projectsRootURL: projectsRoot)
        let coldStart = await source.makeEntriesStream()

        await source.activate()
        await eventuallyHolds("the store's snapshot port is read") { await source.guiSnapshot().isRead }
        let later = await source.makeEntriesStream()
        #expect(await source.guiSnapshot().value?.count == limit + 2)
        await source.shutdown()

        let newest = (0..<limit).map { String(format: "manifest-%02d", $0) }
        #expect(await Self.sessionKeys(of: coldStart) == newest)
        #expect(await Self.sessionKeys(of: later) == newest)
    }

}
