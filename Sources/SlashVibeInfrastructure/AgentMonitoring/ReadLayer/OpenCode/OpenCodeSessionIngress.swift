import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// OpenCode persisted integration (`PersistedSessionOwner`): TUI holding records → jump anchor;
/// manifest × holding records → pair on discovery.
///
/// - The jump anchor comes only from holding records and does not read the manifest: when the session database cannot be read (schema drift, no database file) jumping stays available.
/// - Discovery: the open desktop app lists sessions of any working directory, so every unarchived session in the manifest's
///   display window is discovered; a TUI alone brings in only the session it shows (design/agents/opencode.md "Discovery").
///   Other sessions are brought onto Screen by live frames. Discovery delivers started + descriptor (`AgentPresenceClaim`), and a
///   jump anchor only from a TUI: without one the session is `heldWithoutAnchor`.
///   Over-age eviction takes only the gate, the desktop app or any live TUI: nothing stops being tracked while neither runs.
///   Discovery also replays the session's last turn if it started before this activation, the card's status and time after a
///   restart (design/agents/opencode.md "Record reading"). A later turn comes from live events: its end replayed ahead of the live
///   frame would discard the reply that frame carries. The rows are read at that moment, not taken from the delivered entries: a
///   turn older than the live one would replace it.
///
/// Driving: the manifest stream (`OpenCodeSessionIndexOwner`) updates entries; the engine tick calls `refresh()` to read holding records.
/// The process facts of a round — the desktop app, a live TUI, the service — come from `OpenCodeReachabilityDetector`, the one
/// owner of OpenCode's probes.
public actor OpenCodeSessionIngress: PersistedSessionOwner {
    public nonisolated let batches: AsyncStream<[AgentObservation]>
    private let continuation: AsyncStream<[AgentObservation]>.Continuation

    private let index: OpenCodeSessionIndexOwner
    private let reachability: OpenCodeReachabilityDetector
    private let admission = SessionFreshnessPolicy()
    private var entries: [String: SessionManifestEntry] = [:]
    /// Sessions discovered through manifest pairing; liveness evidence covers only these sessions.
    private var tracked: Set<String> = []
    /// When this activation started monitoring.
    private var monitoringStartedAt = Date.distantPast
    private let logOutcome: @Sendable (String, LogLevel) -> Void
    private var reportedOutcomeIssues: Set<String> = []
    private var consumer: Task<Void, Never>?
    private var isStarted = false
    private var isStopped = false

    public init(
        index: OpenCodeSessionIndexOwner,
        reachability: OpenCodeReachabilityDetector,
        logOutcome: @escaping @Sendable (String, LogLevel) -> Void = { SlashVibeLog.log($0, category: .agent, level: $1) }
    ) {
        self.index = index
        self.reachability = reachability
        self.logOutcome = logOutcome
        let (stream, continuation) = AsyncStream.makeStream(of: [AgentObservation].self)
        self.batches = stream
        self.continuation = continuation
    }

    public func activate() async {
        await activate(now: Date())
    }

    func activate(now: Date) async {
        if isStopped { preconditionFailure("activate() after shutdown(): ingress has terminated and cannot be revived") }
        guard !isStarted else { return }
        isStarted = true
        monitoringStartedAt = now
        let stream = await index.makeEntriesStream()
        consumer = Task { [weak self] in
            for await entry in stream {
                await self?.apply(entry)
            }
        }
    }

    public func deactivate() async {
        isStarted = false
        consumer?.cancel()
        consumer = nil
    }

    public func shutdown() async {
        await deactivate()
        isStopped = true
        continuation.finish()
    }

    public func mappedRolloutFiles() async -> [SessionID: URL] {
        var mapped: [SessionID: URL] = [:]
        for id in tracked {
            if let entry = entries[id], let path = entry.recordPath { mapped[entry.sessionID] = path }
        }
        return mapped
    }

    // MARK: - Eviction (`PersistedSessionOwner`)

    /// The gate of discovery and eviction (design/agents/opencode.md "Discovery"): the desktop app or any live TUI, whichever page
    /// it shows.
    public func isAgentProgramRunning() async -> Bool {
        await reachability.snapshot().agentProgramRunning
    }

    /// Tracked sessions. Empty while deactivated or terminated: the eviction round is registered globally by the engine and does not
    /// start or stop with the plane, and an empty set is what keeps that round idle and read-free after the provider is turned off.
    public func trackedActivities() async -> [TrackedActivity] {
        guard isStarted, !isStopped else { return [] }
        return tracked.compactMap { id in
            entries[id].map { TrackedActivity(sessionID: $0.sessionID, lastActivityAt: $0.lastActivityAt) }
        }
    }

    /// Over-age stop: drop the session from tracking. Nothing reaches the reduction layer (design/perception.md "Display formula");
    /// the shared eviction round decides which sessions this is called for.
    public func stopTracking(_ sessionID: SessionID) async {
        tracked.remove(sessionID.productSessionID)
    }

    /// Test observation surface: the product session ids currently tracked.
    func trackedSessionIDs() -> Set<String> {
        tracked
    }

    /// Keep the index's discovery snapshot bounded without losing the deletion check for an older card.
    public func reconcile() async {
        guard isStarted, !isStopped else { return }
        let tracking = tracked.reduce(into: [String: SessionManifestEntry]()) { $0[$1] = entries[$1] }
        await index.reconcile(tracking: tracking)
    }

    /// Engine tick: discover sessions from the manifest and keep re-issuing jump anchors for sessions that are "tracked ∪ shown by a TUI".
    ///
    /// Manifest discovery only populates sessions inside the session database; sessions rebuilt by live frames are not in the manifest
    /// and can only get an anchor from the fact that "a TUI is showing it", so the two sources are unioned.
    /// The anchor is issued every tick: when a session is swept out of the window, or reopened by a live frame after ending, the content record is rebuilt whole
    /// and the anchor is lost with it, then restored on the next tick; identical anchors are ignored by the reducer as duplicates.
    public func refresh(now: Date = Date()) async {
        guard isStarted, !isStopped else { return }
        let facts = await reachability.snapshot()
        let records = facts.viewers.value ?? []
        let shown = Set(records.compactMap(\.sessionID))
        let desktopAppOpen = facts.guiHost != nil
        let agentProgramRunning = facts.agentProgramRunning
        var discoverable: [String] = []
        for (id, entry) in entries {
            let decision = await SessionAdmission.decide(isTracked: tracked.contains(id)) { agentProgramRunning }
            guard decision == .discover, !entry.isArchived else { continue }
            // The desktop app can open any listed session; a terminal holds only the one it shows.
            guard desktopAppOpen || shown.contains(id) else { continue }
            guard admission.windowEligible(entry.lastActivityAt, missing: .skip, now: now) else { continue }
            discoverable.append(id)
        }
        var batch: [AgentObservation] = []
        if !discoverable.isEmpty, let rows = await index.currentRows() {
            for id in discoverable {
                // A row no longer listed is deleted or past the row limit; keeping its entry would ask for a read every round.
                guard let row = rows[id] else {
                    entries[id] = nil
                    continue
                }
                // The entry may have been archived while the rows were read.
                guard !row.entry.isArchived, entries[id]?.isArchived == false else { continue }
                tracked.insert(id)
                let claim = AgentPresenceClaim(
                    sessionID: row.entry.sessionID,
                    operability: Self.anchorHost(records, viewing: id)
                        .map { AgentPresenceClaim.Operability.anchorable(
                            .terminal(.openCodeSession(host: $0, sessionID: id))
                        ) } ?? .heldWithoutAnchor,
                    descriptor: row.entry.title == nil && row.directory == nil
                        ? nil
                        : SessionDescriptorObservation(title: row.entry.title, workingDirectory: row.directory),
                    occurredAt: row.entry.lastActivityAt ?? now
                )
                batch.append(contentsOf: claim.persistedObservations(observedAt: now))
                batch.append(contentsOf: lastTurnObservations(row, observedAt: now))
            }
        }
        for id in tracked.union(shown) {
            guard let host = Self.anchorHost(records, viewing: id) else { continue }
            batch.append(AgentPresenceClaim.persistedJumpAnchorObservation(
                sessionID: SessionID(product: .openCode, productSessionID: id),
                anchor: .terminal(.openCodeSession(host: host, sessionID: id)),
                observedAt: now
            ))
        }
        guard !batch.isEmpty else { return }
        continuation.yield(batch)
    }

    /// The last turn of a discovered row, if it started before monitoring did: its start and, once finished, its end. A finished turn
    /// with an unknown or missing outcome is not replayed at all, so it shows neither as running nor as a guessed success.
    private func lastTurnObservations(_ row: OpenCodeSessionIndexOwner.Row, observedAt: Date) -> [AgentObservation] {
        guard let turn = row.lastTurn,
              Date(timeIntervalSince1970: TimeInterval(turn.startedMS) / 1_000) < monitoringStartedAt else { return [] }
        var steps: [(atMS: Int64, observation: TurnObservation)] = [(turn.startedMS, .started(TurnStartObservation()))]
        if let endedMS = turn.endedMS {
            switch turn.outcome {
            case "succeeded": steps.append((endedMS, .completed(TurnCompletionObservation())))
            case "failed": steps.append((endedMS, .failed(TurnCompletionObservation())))
            case "interrupted": steps.append((endedMS, .aborted(TurnCompletionObservation())))
            default:
                let issue = turn.outcome == nil ? "missing" : "unrecognized"
                if reportedOutcomeIssues.insert(issue).inserted {
                    logOutcome("openCodeSessionIngress finished turn not replayed, outcome \(issue)", .warning)
                }
                return []
            }
        }
        let turnKey = OpenCodeObservationAdapter.turnKey(created: Double(turn.startedMS))
        return steps.map { step in
            AgentObservation(
                sessionID: row.entry.sessionID,
                occurredAt: Date(timeIntervalSince1970: TimeInterval(step.atMS) / 1_000),
                observedAt: observedAt,
                evidence: .persistedRecord,
                payload: .turn(turnKey: turnKey, parentTurnKey: nil, observation: step.observation)
            )
        }
    }

    /// Anchor host: the TUI showing that session first, otherwise the TUI that most recently switched sessions — the same rule as
    /// `OpenCodeViewerRegistry.jumpTarget(sessionID:)` (a TUI can switch to any session, and the executor reselects the TUI by sessionID; the host here is only for the session label). A TUI whose terminal
    /// is unrecognizable does not take part (no unreliable anchor is constructed).
    private nonisolated static func anchorHost(
        _ records: [OpenCodeViewerRecord], viewing sessionID: String
    ) -> TerminalHost? {
        let candidates = records
            .compactMap { record in
                TerminalContextAnchor.terminalHost(from: record.termProgram).map { (record, $0) }
            }
            .sorted { $0.0.updatedAt > $1.0.updatedAt }
        return (candidates.first { $0.0.sessionID == sessionID } ?? candidates.first)?.1
    }

    /// Archived, which the index also reports for a deleted row, = source-side end: already discovered sessions deliver ended and
    /// stop being tracked.
    private func apply(_ entry: SessionManifestEntry) {
        let id = entry.sessionID.productSessionID
        entries[id] = entry
        guard entry.isArchived, tracked.remove(id) != nil else { return }
        let now = Date()
        continuation.yield([AgentObservation(
            sessionID: entry.sessionID, occurredAt: now, observedAt: now,
            evidence: .persistedRecord, payload: .session(.ended)
        )])
    }
}
