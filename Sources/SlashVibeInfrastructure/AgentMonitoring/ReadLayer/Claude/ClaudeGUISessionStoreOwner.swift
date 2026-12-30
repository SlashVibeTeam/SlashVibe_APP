import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Claude GUI store source (design/read-layer.md "Unified read layer"):
/// the sole read owner of `~/Library/Application Support/Claude-3p/claude-code-sessions`,
/// publishing a manifest stream for all subscribers and answering lookups from its snapshot of the whole list.
///
/// **Driving**: FSEvents (file-granularity events, triggered as soon as the GUI writes the store) + TTL snapshot reconciliation (the engine
/// wakes `reconcile()` every 10s, covering FSEvents dropped events, rediscovery when the GUI opens later, and archive-bit
/// changes). The driving mode only decides when to read; the deliverable is always an entry snapshot.
///
/// **Concurrency model (actor fan-out exemplar `CodexThreadsIndexOwner`)**: reading the GUI store
/// (directory scan + per-file JSON parse) runs in nonisolated async static methods and does not occupy the
/// actor thread; replacing the snapshot and fanning out complete atomically in an isolated section with no await;
/// `onTermination` only creates a Task; termination goes through an explicit `shutdown()`. Concurrent reconciliation (a TTL tick and an
/// FSEvents event arriving together) is merged via `isReconciling` — a merged-away trigger is backstopped by the next TTL tick
/// or the next FSEvents event.
///
/// **Manifest semantics**: cold-start batch, event increments, and TTL full reconciliation are all consumed by this owner;
/// entries are idempotent, last-writer-wins, with no tombstones — archiving (`isArchived`) is the only removal signal,
/// and a hard-deleted GUI store file produces no delivery (card retirement goes through liveness absence). **Manifest bound**:
/// a full read and a new subscription deliver the top-N by activity time descending (`AgentMonitorConstants.manifestLimit`),
/// keyed the same as the admission window; a log is written when the bound cuts entries off (a scale assumption hitting
/// its limit becomes visible). A full read also delivers every older entry that is new or differs from the snapshot it replaces,
/// so a change reaches the consumers whether or not a file event carried that file alone. The snapshot is not bounded: a live card can be older than the newest N, and lookups by
/// `cliSessionID` (jump, liveness, anchor) must still find it. `recordPath` = the derived existing transcript path (`cwd` munge
/// + existence check, see `ClaudeTranscriptLocator`), and nil for no transcript (GUI-only session).
/// **One file per session**: of the files carrying one `cliSessionID`, in any account folder or store root, the newest stands for
/// the session, by activity time and then by the file's modification date (archiving leaves the activity time as it was).
/// TTL reconciliation redelivers unchanged entries — consumers handle it idempotently and use it to re-evaluate the gate (the GUI
/// opened-later scenario).
///
/// **Store missing or unreadable** (`AgentRead`): delivers no entries and keeps watching, so the read recovers once the directory
/// appears or opens (WatchRoot / TTL). A missing store is the steady state of a desktop app that has opened no Code session; an
/// unreadable one is logged once per reason. Neither is an error.
public actor ClaudeGUISessionStoreOwner: SessionManifestSourceOwner {

    /// Manifest subscribers: one independent stream per consumer, with `onTermination` removing asynchronously (idempotent).
    private var entrySubscribers: [UUID: AsyncStream<SessionManifestEntry>.Continuation] = [:]

    private let reader: ClaudeCodeGUISessionStoreReader
    private let projectsRootURL: URL
    private let fileManager: FileManager
    private let watcher: DirectoryEventWatcher
    private var snapshotByCliSessionID: [String: ClaudeCodeGUISessionEntry] = [:]
    /// How the most recent store read ended (`AgentRead`), for the snapshot port; its entries are in the snapshot.
    private var lastRead: AgentRead<Listed> = .notRead
    /// Whether any read has succeeded. `snapshotByCliSessionID` then is what a full read compares against, even when empty;
    /// a later unreadable or missing read keeps both.
    private var hasReadList = false
    /// The value of a read that ended in `read`.
    private struct Listed: Sendable, Equatable {}
    /// The unreadable reason already in the log (see `AgentRead.logUnreadable`).
    private var loggedUnreadableReason: String?
    private var consumerTask: Task<Void, Never>?
    private var isStarted = false
    private var isStopped = false
    /// Reconciliation merge edge: set while a GUI store read is in progress, reset after the read + apply completes.
    private var isReconciling = false
    /// State edge of the manifest truncation log (log once on entering the truncated state, reset on leaving).
    private var hasLoggedManifestTruncation = false

    public init(
        directoryURL: URL,
        projectsRootURL: URL = AgentMonitorPaths.claudeProjectsDirectoryURL(),
        fileManager: FileManager = .default,
        watcherLatency: TimeInterval = 0.5
    ) {
        self.reader = ClaudeCodeGUISessionStoreReader(
            directoryURL: directoryURL,
            fileManager: fileManager
        )
        self.projectsRootURL = projectsRootURL
        self.fileManager = fileManager
        self.watcher = DirectoryEventWatcher(
            rootURL: directoryURL,
            latency: watcherLatency
        )
    }

    /// Subscribe to the manifest stream: each call returns an independent new stream and replays what the stream delivers of the
    /// snapshot (the newest N, activity time descending) — resubscription does not depend on the next TTL tick; when the store is
    /// unavailable (including before the first cold-start reconciliation) the replay is empty. After the terminal state, subscription terminates immediately.
    public func makeEntriesStream() -> AsyncStream<SessionManifestEntry> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: SessionManifestEntry.self,
            bufferingPolicy: .bufferingNewest(1024)
        )
        if isStopped {
            continuation.finish()
            return stream
        }
        if lastRead.isRead {
            for entry in deliveredEntries() {
                continuation.yield(manifestEntry(for: entry))
            }
        }
        entrySubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            // Only create a Task: removal is serialized through the actor mailbox, and is idempotent if late.
            Task { [weak self] in await self?.removeEntrySubscriber(id) }
        }
        return stream
    }

    private func removeEntrySubscriber(_ id: UUID) {
        entrySubscribers[id] = nil
    }

    /// Which of two files of one session is the newer: by activity time, then by modification date. A missing value is the oldest.
    private static func isNewerFile(_ lhs: ClaudeCodeGUISessionEntry, than rhs: ClaudeCodeGUISessionEntry) -> Bool {
        (lhs.lastActivityAt ?? .distantPast, lhs.fileModifiedAt ?? .distantPast)
            > (rhs.lastActivityAt ?? .distantPast, rhs.fileModifiedAt ?? .distantPast)
    }

    /// One entry per session, newest first: of the files carrying one `cliSessionID` the newer (`isNewerFile`) is taken. The order
    /// is activity time descending, missing values last; the session id settles a tie.
    private static func onePerSession(
        _ entries: some Sequence<ClaudeCodeGUISessionEntry>
    ) -> [ClaudeCodeGUISessionEntry] {
        Dictionary(
            entries.map { ($0.cliSessionID, $0) },
            uniquingKeysWith: { isNewerFile($1, than: $0) ? $1 : $0 }
        )
        .values.sorted {
            ($0.lastActivityAt ?? .distantPast, $0.cliSessionID) > ($1.lastActivityAt ?? .distantPast, $1.cliSessionID)
        }
    }

    /// The part of the snapshot the manifest stream delivers.
    private func deliveredEntries() -> ArraySlice<ClaudeCodeGUISessionEntry> {
        Self.onePerSession(snapshotByCliSessionID.values).prefix(AgentMonitorConstants.manifestLimit)
    }

    /// Start: cold-start batch delivery → start FSEvents consumption.
    /// Idempotent; cannot be started again after the terminal state. Cold-start reconciliation runs in the consumer task — the full disk read and
    /// transcript existence check do not land on the caller thread. Each activation round resubscribes to the event stream: cancelling the previous
    /// consumer task only terminates its own subscription. Create the consumer task first, then `watcher.activate()`
    /// (assembly-order constraint, design/mechanisms.md "Startup, pause and exit": start the stream's consumer first, then activate the producer).
    public func activate() {
        if isStopped {
            preconditionFailure("activate() after shutdown(): manifest source has terminated and cannot be revived")
        }
        guard !isStarted else { return }
        isStarted = true

        let watcher = self.watcher
        consumerTask = Task { [weak self] in
            await self?.reconcileColdStart()
            for await changedPaths in watcher.makeEventsStream() {
                await self?.handleChangedPaths(changedPaths)
            }
        }
        watcher.activate()
    }

    private func reconcileColdStart() async {
        guard isStarted, !isStopped else { return }
        await runReconcile()
    }

    /// TTL reconciliation (engine 10s wake): full re-read, deliver entries.
    /// FSEvents dropped events and rediscovery when the GUI opens later are both backstopped by this tick.
    public func reconcile() async {
        guard isStarted, !isStopped else { return }
        await runReconcile()
    }

    /// Gate deactivated: stop FSEvents and event consumption, keep the stream and snapshot baseline for reuse on reactivation.
    public func deactivate() async {
        let task = takeConsumerTask()
        watcher.deactivate()
        task?.cancel()
        await task?.value
    }

    /// Process exit path: permanently end the manifest streams.
    public func shutdown() async {
        await deactivate()
        guard !isStopped else { return }
        isStopped = true
        watcher.shutdown()
        finishEntrySubscribers()
    }

    /// Take the event consumption task and reset the start state. `deactivate()` must take it first and then await —
    /// with the order reversed, the consumer task re-entering the actor during the await suspension would see a stale start state.
    private func takeConsumerTask() -> Task<Void, Never>? {
        let task = consumerTask
        consumerTask = nil
        isStarted = false
        return task
    }

    /// Terminate all manifest subscription streams. Remove from the table first, then finish: the asynchronous removal task of onTermination may enter the actor
    /// concurrently with this traversal.
    private func finishEntrySubscribers() {
        let doomed = Array(entrySubscribers.values)
        entrySubscribers.removeAll()
        for continuation in doomed {
            continuation.finish()
        }
    }

    /// The entry standing for a session across the roots (`onePerSession`) — used by ingress's GUI-only tracking (the file path
    /// of mappedRolloutFiles) and the descriptor (title / cwd). One cache lookup per root, with zero duplicate IO: the ingress
    /// asks at every delivery.
    public static func guiSessionEntry(
        forCliSessionID cliSessionID: String,
        in owners: [ClaudeGUISessionStoreOwner]
    ) async -> ClaudeCodeGUISessionEntry? {
        var copies: [ClaudeCodeGUISessionEntry] = []
        for owner in owners {
            if let entry = await owner.cachedEntry(forCliSessionID: cliSessionID) {
                copies.append(entry)
            }
        }
        return onePerSession(copies).first
    }

    private func cachedEntry(forCliSessionID cliSessionID: String) -> ClaudeCodeGUISessionEntry? {
        // A missing or unreadable root keeps its last list only as the baseline for the next successful read.
        guard lastRead.isRead else { return nil }
        return snapshotByCliSessionID[cliSessionID]
    }

    /// Snapshot of every GUI session entry of the list, delivered by the manifest stream or not (including archived, filtered by
    /// consumers as needed), with how the read ended — the read surface of liveness evidence and anchor derivation (snapshot port,
    /// no direct disk read). Freshness = FSEvents + 10s TTL fallback. Before the first cold-start reconciliation the read is `notRead`; a missing or unreadable store carries no
    /// entries.
    public func guiSnapshot() -> AgentRead<[ClaudeCodeGUISessionEntry]> {
        lastRead.map { _ in Array(snapshotByCliSessionID.values) }
    }

    /// The read of several store roots: one entry per session (`onePerSession`, so an old archived copy in one root does not hide
    /// a newer one in another), and the whole is `read` if any root is. Otherwise the first state other than `missing`, in root
    /// order, says why: some root has a list that cannot be read, or was not read yet. Roots that are all `missing` read as
    /// one missing root.
    public static func union(of owners: [ClaudeGUISessionStoreOwner]) async -> AgentRead<[ClaudeCodeGUISessionEntry]> {
        var entries: [ClaudeCodeGUISessionEntry] = []
        var isRead = false
        var unread: AgentRead<[ClaudeCodeGUISessionEntry]> = .missing
        for owner in owners {
            let read = await owner.guiSnapshot()
            if let readEntries = read.value {
                isRead = true
                entries += readEntries
            } else if unread == .missing, read != .missing {
                unread = read
            }
        }
        return isRead ? .read(onePerSession(entries)) : unread
    }

    /// What the lists of all store roots say about one session, for opening it in the desktop app.
    public enum SessionLookup: Sendable, Equatable {
        /// `guiSessionID` is the entry's `sessionId` without its `local_` prefix.
        case found(guiSessionID: String)
        case archived
        case notListed
        /// No root's list was read; `reason` says which of `AgentRead`'s states `union` reports.
        case listUnavailable(reason: String)
        /// The entry's `sessionId` is not of the `local_<id>` shape.
        case unprefixedSessionID
    }

    /// jump fire lookup: cliSessionId → GUI sessionId with the `local_` prefix stripped (a de-dup hit on the GUI in-memory key,
    /// see `stripLocalPrefix` in the reader). Reads the snapshot caches (`union`), with zero duplicate IO.
    public static func lookUpSession(
        cliSessionID: String,
        in owners: [ClaudeGUISessionStoreOwner]
    ) async -> SessionLookup {
        switch await union(of: owners) {
        case .notRead:
            return .listUnavailable(reason: "not read yet")
        case .missing:
            return .listUnavailable(reason: "missing")
        case .unreadable(let reason):
            return .listUnavailable(reason: "unreadable: \(reason)")
        case .read(let entries):
            guard let entry = entries.first(where: { $0.cliSessionID == cliSessionID }) else { return .notListed }
            guard !entry.isArchived else { return .archived }
            guard let guiSessionID = ClaudeCodeGUISessionStoreReader.stripLocalPrefix(entry.sessionID) else {
                return .unprefixedSessionID
            }
            return .found(guiSessionID: guiSessionID)
        }
    }

    // MARK: - Reconciliation

    /// FSEvents batch handling: file-granularity incremental re-read of `local_*.json`; when a directory-level
    /// change appears in the batch (account / org directory added or removed, watch root changed) it degrades to full reconciliation.
    private func handleChangedPaths(_ paths: [URL]) async {
        guard isStarted, !isStopped else { return }
        let localFiles = paths.filter {
            $0.lastPathComponent.hasPrefix("local_") && $0.pathExtension == "json"
        }
        guard localFiles.count == paths.count else {
            await runReconcile()
            return
        }
        let parsed = await Self.parseEntries(at: localFiles)
        applyIncrements(parsed)
    }

    /// One round of full reconciliation: read the GUI store (outside the actor) → apply (isolated section with no await). A concurrent trigger arriving
    /// while a read is in progress is merged directly — a merged-away trigger is backstopped by the next TTL tick or the next
    /// FSEvents event.
    private func runReconcile() async {
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        let snapshot = await Self.readAllSessions(reader)
        applyFullSnapshot(snapshot)
    }

    /// Full re-read + snapshot replacement + delivery (isolated section, no await in the call chain). Delivered: the newest N, and
    /// each older entry whose value differs from the replaced snapshot's. The first successful read has nothing to compare with
    /// and delivers the newest N only.
    private func applyFullSnapshot(_ read: AgentRead<[ClaudeCodeGUISessionEntry]>) {
        lastRead = read.map { _ in Listed() }
        read.logUnreadable(into: &loggedUnreadableReason, source: "claudeGuiStore")
        guard let readEntries = read.value else { return }

        let previous = snapshotByCliSessionID
        let hasBaseline = hasReadList
        hasReadList = true
        let entries = Self.onePerSession(readEntries)
        snapshotByCliSessionID = Dictionary(uniqueKeysWithValues: entries.map { ($0.cliSessionID, $0) })
        logManifestTruncationIfNeeded(truncated: entries.count > AgentMonitorConstants.manifestLimit)
        for (rank, entry) in entries.enumerated()
        where rank < AgentMonitorConstants.manifestLimit || (hasBaseline && previous[entry.cliSessionID] != entry) {
            deliver(manifestEntry(for: entry))
        }
    }

    /// Single-file incremental apply (isolated section). A deleted / unparseable file is handled as vanished. A changed entry is
    /// delivered at once, however old: the consumer's activity window judges it.
    private func applyIncrements(_ parsed: [(url: URL, entry: ClaudeCodeGUISessionEntry?)]) {
        for (url, entry) in parsed {
            guard let entry else {
                if let key = snapshotByCliSessionID.first(where: { $0.value.fileURL == url })?.key {
                    snapshotByCliSessionID[key] = nil
                }
                continue
            }
            // A newer file of this session keeps standing for it.
            if let held = snapshotByCliSessionID[entry.cliSessionID], held.fileURL != entry.fileURL,
               Self.isNewerFile(held, than: entry) {
                continue
            }
            snapshotByCliSessionID[entry.cliSessionID] = entry
            deliver(manifestEntry(for: entry))
        }
    }

    /// Entry fan-out (isolated section): cancelled subscribers are removed in place (idempotent if onTermination is late).
    /// Each stream is bounded; an entry pushed out of a full one is logged.
    private func deliver(_ entry: SessionManifestEntry) {
        var terminated: [UUID] = []
        for (id, continuation) in entrySubscribers {
            switch continuation.yield(entry) {
            case .terminated:
                terminated.append(id)
            case .dropped:
                SlashVibeLog.log(
                    "claudeGuiStore manifest entry dropped reason=queue full", category: .agent, level: .warning)
            default:
                break
            }
        }
        for id in terminated {
            entrySubscribers[id] = nil
        }
    }

    /// Manifest truncation observability: log once on entering the truncated state, reset on leaving — no per-tick log spam
    /// (isolated section).
    private func logManifestTruncationIfNeeded(truncated: Bool) {
        if truncated && !hasLoggedManifestTruncation {
            hasLoggedManifestTruncation = true
            SlashVibeLog.log(
                "claudeGuiStore manifest truncated to \(AgentMonitorConstants.manifestLimit) entries",
                category: .agent,
                level: .info
            )
        } else if !truncated {
            hasLoggedManifestTruncation = false
        }
    }

    private func manifestEntry(for entry: ClaudeCodeGUISessionEntry) -> SessionManifestEntry {
        SessionManifestEntry(
            sessionID: SessionID(product: .claudeCode, productSessionID: entry.cliSessionID),
            title: entry.title,
            lastActivityAt: entry.lastActivityAt,
            recordPath: ClaudeTranscriptLocator.existingTranscriptURL(
                cliSessionID: entry.cliSessionID,
                cwd: entry.cwd,
                projectsRoot: projectsRootURL,
                fileManager: fileManager
            ),
            isArchived: entry.isArchived
        )
    }

    // MARK: - Read the GUI store (outside the actor)

    /// Directory scan + per-file JSON parse (an async nonisolated function runs on the global concurrent
    /// executor and does not occupy the actor thread).
    private nonisolated static func readAllSessions(
        _ reader: ClaudeCodeGUISessionStoreReader
    ) async -> AgentRead<[ClaudeCodeGUISessionEntry]> {
        reader.readAllSessions()
    }

    /// Single-file parse on the event path (outside the actor). A parse failure / file deletion keeps the URL with nil,
    /// for the apply section to handle as vanished.
    private nonisolated static func parseEntries(
        at urls: [URL]
    ) async -> [(url: URL, entry: ClaudeCodeGUISessionEntry?)] {
        urls.map { url in (url, ClaudeCodeGUISessionStoreReader.parseEntry(at: url)) }
    }
}
