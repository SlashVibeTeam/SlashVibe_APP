import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Claude transcript ingress — persisted integration (Claude on-disk source of truth).
///
/// This class is a **consumer** of the manifest stream + line-increment stream, with no polling loop or directory enumeration of its own:
/// - **Discovery** = subscribing to the manifest stream — the registry source (CLI runtime, entries already passed the holding judgment) and
///   the GUI store source (GUI list, driven by FSEvents + TTL; one source per subscription-form root).
/// - **Line reading** = subscribing to the tail pool (`FileTailSource`, woken every 3s by the unified tick engine),
///   one subscription per session, with the start offset = reverse-locating the start of the last main turn (replayed unconditionally
///   on discovery, same reading as Codex).
/// - **Eviction** = over-age goes through the shared `PersistedSessionOwner.evictStaleSessions` (woken every 10s by the engine, based
///   on the continuously refreshed most recent activity time of the manifest stream, judged the same for tracked / GUI-only); file
///   disappearance (including compaction rename) goes through the tail stream termination callback; GUI-only sessions are evicted by the
///   archive bit, and hard deletion is wrapped up by liveness miss.
///
/// Business semantics:
/// - **Admission gate** (design/agents/claude.md "Discovery"): when all tools are off, nothing is discovered or evicted — a persisted record
///   alone cannot prove a session is alive. The fact comes from `ClaudeReachabilityDetector`, the one owner of Claude's process probes
///   (design/mechanisms.md "Process probes"). Below the gate there is still a session-level discovery predicate ("discovered ⇒ operable"):
///   registry holding (source verified) ∨ desktop app running ∧ unarchived member of the GUI list.
/// - **Anchor**: goes uniformly through `anchorResolver` (which contains the same-order
///   fallback of CLI terminal derivation → GUI deep link); an already tracked session with no anchor gets one application anchor re-emitted after the GUI opens
///   (the TTL redelivery of the GUI manifest stream triggers re-evaluation — the anchor can be re-emitted even if the GUI opens later).
/// - Transcript discovery still reads meta once (title reverse scan / cwd / first-line timestamp) — the read-layer port
///   contract leaves "start offset and discovery-time meta reading" to the consumer (see the `FileTailSource` documentation).
///
/// Tail observation has no gate — the gate applies only to discovery and eviction, and line increments of already tracked sessions keep reducing. Registry missing or unreadable ⇒ the CLI branch narrows (no entries, no discovery), and the GUI branch
/// is an independent evidence surface and is not blocked.
public actor ClaudeTranscriptIngress: PersistedSessionOwner {

    public let batches: AsyncStream<[AgentObservation]>
    private let batchesContinuation: AsyncStream<[AgentObservation]>.Continuation

    /// The GUI store source is one per subscription-form root (official `Claude` / custom-3p `Claude-3p` /
    /// dev variants, see `AgentMonitorPaths.claudeGuiSessionStoreDirectoryURLs`);
    /// the manifest streams are subscribed per source, and session-level reverse lookup takes the first hit in order.
    private let guiManifests: [ClaudeGUISessionStoreOwner]
    private let registryManifest: ClaudeSessionRegistryOwner
    private let tailPool: FileTailPool
    private let clock: @Sendable () -> Date
    /// The process facts of a round (design/mechanisms.md "Process probes"): whether an agent program runs, and whether the
    /// desktop app runs.
    private let reachability: ClaudeReachabilityDetector
    /// Jump anchor derivation: registry → pid → tty/host → JumpAnchor, including the GUI deep link
    /// fallback; if none can be derived → nil (an honest none).
    private let anchorResolver: @Sendable (SessionID) async -> JumpAnchor?
    /// Whether a desktop conversation is what the user is looking at now, asked by its GUI session id when its reply comes
    /// out and, while it still waits, when Claude comes to the front (design/agents/claude.md "Reply wait"). It must answer
    /// within a second: at turn end the session's tail waits for it.
    private let conversationSight: @Sendable (String) async -> ClaudeConversationSight
    /// One element each time the desktop app becomes the frontmost app. Asked for on every activation of this ingress and
    /// consumed until it is deactivated.
    private let claudeActivations: @Sendable () -> AsyncStream<Void>

    private var tracked: [String: TrackedTranscript] = [:]
    /// GUI-only sessions (manifest entry `recordPath == nil` — there is a GUI session file but no derivable
    /// transcript): cliSessionID → tracked state. Admission and transcript discovery share the same
    /// 24h activity window (the window gate is before the observation-mode fork); once a CLI transcript appears it is upgraded to
    /// tracked (the CLI is the primary source).
    private var trackedGuiOnly: [String: TrackedGUIOnlySession] = [:]
    private var consumerTasks: [Task<Void, Never>] = []
    private var isStarted = false
    private var isShutdown = false

    /// Source of a manifest entry (the discovery predicate branches by source: registry = verified holding, GUI store = list membership).
    /// Infrastructure-internal assembly semantics, not entering the Domain entry (the shallowest common layer).
    enum ManifestOrigin {
        case registry
        case gui
    }

    private struct TrackedTranscript {
        let fileURL: URL
        var title: String?
        var cwd: String?
        var currentTurnKey: String?
        var hasEmittedJumpAnchor: Bool
        /// Most recent activity (the sole refresh source = max-merge of manifest activity values; tail line increments take no part in
        /// renewal — the time criterion is unified to real activity across the whole chain).
        var lastActivityAt: Date?
        /// The latest `approvalDialogsClosedAt` sent on; the manifest re-delivers it with every entry.
        var approvalDialogsClosedAt: Date?
        var tailTask: Task<Void, Never>?
        /// Whether the current turn waits for the user's reply.
        var replyWait = ClaudeReplyWaitTracker()
    }

    private struct TrackedGUIOnlySession {
        var fileURL: URL
        var title: String?
        /// Most recent activity (the over-age eviction baseline, sourced from the manifest activity value as with transcript discovery;
        /// falls back to the discovery time when missing).
        var lastActivityAt: Date?
        /// Same meaning as on a tracked transcript.
        var approvalDialogsClosedAt: Date?
    }

    /// 24h window criterion (single source of numeric semantics). On the Claude side a missing activity value = let through, with semantics by source: registry
    /// source = process holding is a stronger presence signal than time; GUI store source = a just-created zero-turn session store has not written an
    /// activity value, there is no better criterion, so it is let through by list membership.
    private let admission = SessionFreshnessPolicy()

    public init(
        guiManifests: [ClaudeGUISessionStoreOwner],
        registryManifest: ClaudeSessionRegistryOwner,
        tailPool: FileTailPool,
        reachability: ClaudeReachabilityDetector,
        anchorResolver: @escaping @Sendable (SessionID) async -> JumpAnchor? = { _ in nil },
        conversationSight: @escaping @Sendable (String) async -> ClaudeConversationSight = { _ in
            .notSeen(reason: "what the Mac shows is unknown")
        },
        claudeActivations: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.guiManifests = guiManifests
        self.registryManifest = registryManifest
        self.tailPool = tailPool
        self.reachability = reachability
        self.anchorResolver = anchorResolver
        self.conversationSight = conversationSight
        self.claudeActivations = claudeActivations
        self.clock = clock

        let (stream, continuation) = AsyncStream.makeStream(of: [AgentObservation].self)
        self.batches = stream
        self.batchesContinuation = continuation
    }

    /// Start manifest stream consumption (the downstream consumer has been prepared in advance by Runtime; the upstream source is
    /// activated after this method, and the cold-start batch goes into the buffer without loss). Each activation round resubscribes to the two manifest streams
    /// (subscription comes with replay: the full set missed while deactivated is filled in on the spot); on reactivation, tail subscriptions are reattached
    /// for tracked sessions — `deactivate()` stops subscriptions but keeps tracked, and TTL redelivery only refreshes the activity time and
    /// does not rebuild subscriptions; resubscription reads from the "replay on discovery" start point, and the reducer is idempotent per turnKey.
    public func activate() async {
        if isShutdown {
            preconditionFailure("activate() after shutdown(): ingress has terminated and cannot be revived")
        }
        isStarted = true
        guard consumerTasks.isEmpty else { return }
        // Collect first, then reattach: startTail writes tracked, and mutating the dictionary during iteration is unsafe.
        let resumable: [(sessionKey: String, fileURL: URL)] = tracked.compactMap { key, entry in
            guard entry.tailTask == nil else { return nil }
            return (sessionKey: key, fileURL: entry.fileURL)
        }
        for item in resumable {
            startTail(sessionKey: item.sessionKey, transcriptURL: item.fileURL)
        }
        let guiTasks = guiManifests.map { guiManifest in
            Task { [weak self, guiManifest] in
                for await entry in await guiManifest.makeEntriesStream() {
                    guard let self else { return }
                    await self.admit(entry, origin: .gui, now: self.clock())
                }
            }
        }
        let registryTask = Task { [weak self, registryManifest] in
            for await entry in await registryManifest.makeEntriesStream() {
                guard let self else { return }
                await self.admit(entry, origin: .registry, now: self.clock())
            }
        }
        let activations = claudeActivations()
        let activationTask = Task { [weak self] in
            for await _ in activations {
                guard let self else { return }
                await self.rereadWaitingReplies()
            }
        }
        consumerTasks = guiTasks + [registryTask, activationTask]
    }

    /// Gate deactivated: stop manifest and activation consumption and all tail subscriptions, keeping the `batches`
    /// continuation for reuse on reactivation. The tracked table is kept (the disk is still the source of truth), and on
    /// reactivation `activate()` reattaches tail subscriptions and the manifest stream's TTL reconciliation refreshes
    /// activity times.
    public func deactivate() async {
        isStarted = false
        let tasks = consumerTasks
        consumerTasks = []
        for task in tasks {
            task.cancel()
        }
        for task in tasks {
            await task.value
        }
        for key in Array(tracked.keys) {
            tracked[key]?.tailTask?.cancel()
            tracked[key]?.tailTask = nil
        }
    }

    /// Process exit path: stop consumption and end the batches stream, for the coordinator to reclaim the consumer.
    public func shutdown() async {
        guard !isShutdown else { return }
        isShutdown = true
        await deactivate()
        batchesContinuation.finish()
    }

    // MARK: - Discovery (manifest stream consumption)

    /// Multi-store-root session-level reverse lookup: a session record exists only in the store corresponding to the subscription form that created it
    /// (the same cliSessionID is not duplicated across stores), and the first hit in candidate-root order is the owning store.
    private func guiSessionEntry(forCliSessionID cliSessionID: String) async -> ClaudeCodeGUISessionEntry? {
        for guiManifest in guiManifests {
            if let entry = await guiManifest.guiSessionEntry(forCliSessionID: cliSessionID) {
                return entry
            }
        }
        return nil
    }

    /// internal (not private): driven directly by tests.
    func admit(_ entry: SessionManifestEntry, origin: ManifestOrigin, now: Date) async {
        let sessionKey = entry.sessionID.productSessionID

        switch await SessionAdmission.decide(
            isTracked: tracked[sessionKey] != nil,
            agentProgramRunning: { [reachability] in await reachability.snapshot().agentProgramRunning })
        {
        case .refreshTracked:
            await refreshTracked(entry, sessionKey: sessionKey, origin: origin, now: now)
        case .wait:
            // Nothing is built while no agent program runs (design/agents/claude.md "Discovery"). Card cleanup is left to the
            // liveness miss, and the next re-delivery decides again.
            return
        case .discover:
            await discover(entry, sessionKey: sessionKey, origin: origin, now: now)
        }
        if let closedAt = entry.approvalDialogsClosedAt {
            reportApprovalDialogsClosed(sessionKey: sessionKey, at: closedAt, now: now)
        }
        if origin == .gui {
            await endSessionsLeft(byConversationOf: sessionKey, now: now)
            await reconcileReplyWait(sessionKey: sessionKey, now: now)
        }
    }

    /// A rewind in the desktop app continues the conversation in a new CLI session and lists the old one in
    /// `priorCliSessionIds` (design/agents/claude.md "Follow"). The list is the source's declaration that the old session
    /// left the visible session set, so it ends like a vanished transcript; otherwise its card would stay beside the new one,
    /// at an earlier round, until its activity validity runs out. A rewind needs earlier turns, so the session it left has a
    /// transcript: GUI-only sessions are not concerned.
    private func endSessionsLeft(byConversationOf sessionKey: String, now: Date) async {
        guard let guiEntry = await guiSessionEntry(forCliSessionID: sessionKey) else { return }
        for prior in guiEntry.priorCliSessionIDs where prior != sessionKey {
            endTrackedSession(sessionKey: prior, now: now)
        }
    }

    /// The gate does not apply to a tracked transcript: the title is a live value, and a rename that had not arrived before the
    /// agent program exited would be lost permanently (`PersistedSessionOwner` contract). TTL re-delivery is the carrier that
    /// re-evaluates the values: the title, the GUI deep-link anchor once the desktop app runs, and the most recent activity.
    private func refreshTracked(
        _ entry: SessionManifestEntry, sessionKey: String, origin: ManifestOrigin, now: Date
    ) async {
        guard var existing = tracked[sessionKey] else { return }
            if let title = entry.title, title != existing.title {
                existing.title = title
                emitTitleUpdate(sessionID: entry.sessionID, title: title, now: now)
            }
            if origin == .gui, !entry.isArchived, !existing.hasEmittedJumpAnchor,
               await reachability.snapshot().guiRunning {
                let sessionID = SessionID(product: .claudeCode, productSessionID: sessionKey)
                batchesContinuation.yield([
                    AgentPresenceClaim.persistedJumpAnchorObservation(
                        sessionID: sessionID,
                        anchor: .application(.claudeDesktopSession(sessionID: sessionKey)),
                        observedAt: now
                    )
                ])
                existing.hasEmittedJumpAnchor = true
            }
            if let activity = entry.lastActivityAt {
                existing.lastActivityAt = max(existing.lastActivityAt ?? .distantPast, activity)
            }
        tracked[sessionKey] = existing
    }

    /// The agent's own discovery condition below the gate (design/agents/claude.md "Discovery"): the registry holds the session,
    /// or the desktop app runs and the session is a GUI list member. The 24-hour window follows either way.
    private func discover(
        _ entry: SessionManifestEntry, sessionKey: String, origin: ManifestOrigin, now: Date
    ) async {
        switch origin {
        case .registry:
            // CLI discovery: the registry source has already passed the holding judgment; when an entry has no activity time it is let through — holding
            // itself is a strong presence signal.
            guard let recordPath = entry.recordPath else { return }
            // The registry `updatedAt` includes launch writes (opening an old session in the GUI launches the host process),
            // which is not turn evidence — before admission, validate against the timestamp of the transcript's last real turn line
            // (`SessionManifestEntry.lastActivityAt` semantic contract; the tracking baseline still takes the manifest value).
            let activity = ClaudeTranscriptMeta.lastTurnActivity(in: recordPath) ?? entry.lastActivityAt
            guard admission.windowEligible(activity, missing: .admit, now: now) else { return }
            await discoverTranscript(
                sessionKey: sessionKey,
                transcriptURL: recordPath,
                origin: origin,
                lastActivityAt: entry.lastActivityAt,
                now: now)

        case .gui:
            // Archived = the removal signal of GUI-only sessions (the sole tombstone semantics); tracked transcript
            // sessions are not evicted by archive (retirement goes through liveness miss).
            if entry.isArchived {
                if trackedGuiOnly[sessionKey] != nil {
                    batchesContinuation.yield([Self.endedObservation(sessionKey, now: now)])
                    trackedGuiOnly[sessionKey] = nil
                }
                return
            }
            guard await reachability.snapshot().guiRunning else { return }
            // The 24h window gate sits before the observation-mode fork: GUI list membership is the discovery predicate and does not exempt
            // narrowing of the activity window (design/mechanisms.md §Parameters "Scan window") — transcript and GUI-only
            // are two observation carriers under the same admission semantics.
            guard admission.windowEligible(entry.lastActivityAt, missing: .admit, now: now) else { return }
            if let recordPath = entry.recordPath {
                await discoverTranscript(
                    sessionKey: sessionKey,
                    transcriptURL: recordPath,
                    origin: origin,
                    lastActivityAt: entry.lastActivityAt,
                    now: now)
            } else if trackedGuiOnly[sessionKey] == nil {
                await discoverGuiOnly(sessionKey: sessionKey, manifestEntry: entry, now: now)
            } else if var guiOnly = trackedGuiOnly[sessionKey],
                      let guiEntry = await guiSessionEntry(forCliSessionID: sessionKey) {
                // Already tracked GUI-only session: the account/org directory may change, so refresh the file path;
                // title changes land as descriptor observations under the same rule as transcript sessions.
                guiOnly.fileURL = guiEntry.fileURL
                if let activity = guiEntry.lastActivityAt {
                    guiOnly.lastActivityAt = max(guiOnly.lastActivityAt ?? .distantPast, activity)
                }
                if let title = guiEntry.title, title != guiOnly.title {
                    guiOnly.title = title
                    emitTitleUpdate(sessionID: entry.sessionID, title: title, now: now)
                }
                trackedGuiOnly[sessionKey] = guiOnly
            }
        }
    }

    /// Sends the newly closed dialogs of a tracked session, transcript or GUI-only, dated by the time the registry gives them.
    private func reportApprovalDialogsClosed(sessionKey: String, at closedAt: Date, now: Date) {
        guard tracked[sessionKey] != nil || trackedGuiOnly[sessionKey] != nil else { return }
        let sent = tracked[sessionKey]?.approvalDialogsClosedAt ?? trackedGuiOnly[sessionKey]?.approvalDialogsClosedAt
        guard closedAt > (sent ?? .distantPast) else { return }
        tracked[sessionKey]?.approvalDialogsClosedAt = closedAt
        trackedGuiOnly[sessionKey]?.approvalDialogsClosedAt = closedAt
        batchesContinuation.yield([
            Self.sessionObservation(sessionKey, .approvalDialogsClosed, occurredAt: closedAt, observedAt: now)
        ])
    }

    /// Live title value update (`PersistedSessionOwner` contract): a title change redelivered by the manifest
    /// lands as a descriptor observation, merged by the reducer into the already built session via last-writer-wins.
    private func emitTitleUpdate(sessionID: SessionID, title: String, now: Date) {
        SlashVibeLog.log(
            "title.refresh session=claudeCode/\(String(sessionID.productSessionID.prefix(12))) "
                + "title=\(title.prefix(30))",
            category: .agent,
            level: .debug
        )
        batchesContinuation.yield([Self.descriptorUpdate(sessionID, title: title, cwd: nil, now)])
    }

    /// Transcript discovery: single meta read + anchor pairing + presence claim + tail subscription.
    /// `lastActivityAt` takes the manifest entry's activity time (registry updatedAt / GUI
    /// lastActivityAt, same source as the file mtime) — the baseline for over-age eviction; falls back to the discovery time when missing.
    private func discoverTranscript(
        sessionKey: String,
        transcriptURL: URL,
        origin: ManifestOrigin,
        lastActivityAt: Date?,
        now: Date
    ) async {
        let meta = ClaudeTranscriptMeta.scanMeta(of: transcriptURL)
        let sessionID = SessionID(product: .claudeCode, productSessionID: sessionKey)
        // Anchor: the derivation resolver takes priority (including the same-order fallback of CLI terminal → GUI deep link); GUI list
        // membership means the deep-link target exists, and when derivation yields nothing the ingress side falls back to direct assignment — equivalent in order to the old
        // `(cliHeld ? resolver : nil) ?? (guiListed ? appAnchor : nil)`.
        let anchor: JumpAnchor?
        if let resolved = await anchorResolver(sessionID) {
            anchor = resolved
        } else if origin == .gui, await reachability.snapshot().guiRunning {
            anchor = .application(.claudeDesktopSession(sessionID: sessionKey))
        } else {
            anchor = nil
        }
        // The registry source and a GUI store source are separate streams and can both deliver a session while the first
        // discovery is suspended above. The second delivery must not start a second tail.
        guard tracked[sessionKey] == nil else { return }
        tracked[sessionKey] = TrackedTranscript(
            fileURL: transcriptURL,
            title: meta.title,
            cwd: meta.cwd,
            currentTurnKey: nil,
            hasEmittedJumpAnchor: anchor != nil,
            lastActivityAt: lastActivityAt ?? now,
            tailTask: nil
        )
        // CLI transcript appears → remove from GUI-only tracking (the CLI is the primary source).
        trackedGuiOnly[sessionKey] = nil

        let claim = AgentPresenceClaim(
            sessionID: sessionID,
            operability: anchor.map(AgentPresenceClaim.Operability.anchorable) ?? .heldWithoutAnchor,
            descriptor: (meta.title != nil || meta.cwd != nil)
                ? SessionDescriptorObservation(title: meta.title, workingDirectory: meta.cwd)
                : nil,
            occurredAt: meta.startedAt ?? now)
        batchesContinuation.yield(claim.persistedObservations(observedAt: now))
        startTail(sessionKey: sessionKey, transcriptURL: transcriptURL)
    }

    /// GUI-only session discovery (there is a GUI session file but no derivable transcript — the admission window has already
    /// passed the gate before the fork): deep-link anchor + presence claim, no tail attached. It runs only while the desktop app
    /// runs (`discover`): GUI list files remain on disk after the app exits and cannot alone serve as presence evidence.
    private func discoverGuiOnly(
        sessionKey: String,
        manifestEntry: SessionManifestEntry,
        now: Date
    ) async {
        guard let guiEntry = await guiSessionEntry(forCliSessionID: sessionKey) else { return }
        // A concurrent delivery may have discovered the session meanwhile, as a GUI-only session or through its transcript.
        guard trackedGuiOnly[sessionKey] == nil, tracked[sessionKey] == nil else { return }
        trackedGuiOnly[sessionKey] = TrackedGUIOnlySession(
            fileURL: guiEntry.fileURL,
            title: guiEntry.title,
            lastActivityAt: guiEntry.lastActivityAt ?? now
        )
        let sessionID = SessionID(product: .claudeCode, productSessionID: sessionKey)
        let claim = AgentPresenceClaim(
            sessionID: sessionID,
            operability: .anchorable(.application(.claudeDesktopSession(sessionID: sessionKey))),
            descriptor: (guiEntry.title != nil || guiEntry.cwd != nil)
                ? SessionDescriptorObservation(title: guiEntry.title, workingDirectory: guiEntry.cwd)
                : nil,
            occurredAt: guiEntry.createdAt ?? now)
        batchesContinuation.yield(claim.persistedObservations(observedAt: now))
    }

    // MARK: - Eviction (`PersistedSessionOwner`)

    /// The gate of discovery and eviction (design/agents/claude.md "Discovery"): neither the desktop app nor a `claude` process is running.
    public func isAgentProgramRunning() async -> Bool {
        await reachability.snapshot().agentProgramRunning
    }

    /// Tracked transcripts and GUI-only sessions. Empty while deactivated or terminated: the eviction round is registered globally
    /// by the engine and does not start or stop with the plane, and an empty set is what keeps that round idle and probe-free
    /// after the provider is turned off.
    public func trackedActivities() async -> [TrackedActivity] {
        guard isStarted, !isShutdown else { return [] }
        var activities = tracked.map {
            TrackedActivity(sessionID: SessionID(product: .claudeCode, productSessionID: $0.key), lastActivityAt: $0.value.lastActivityAt)
        }
        activities += trackedGuiOnly.map {
            TrackedActivity(sessionID: SessionID(product: .claudeCode, productSessionID: $0.key), lastActivityAt: $0.value.lastActivityAt)
        }
        return activities
    }

    /// Over-age stop: stop the tail and drop the session, transcript or GUI-only. Nothing reaches the reduction layer
    /// (design/perception.md "Display formula"); the shared eviction round decides which sessions this is called for.
    public func stopTracking(_ sessionID: SessionID) async {
        let sessionKey = sessionID.productSessionID
        stopReading(sessionKey: sessionKey)
        trackedGuiOnly[sessionKey] = nil
    }

    /// Tail stream termination = transcript vanished (cleanup / move / compaction rename) — corresponds to the old
    /// rescan's fileExists eviction. When the manifest stream later delivers a new recordPath it is rediscovered.
    private func handleTailEnded(sessionKey: String) {
        guard tracked[sessionKey] != nil else { return }
        endTrackedSession(sessionKey: sessionKey, now: clock())
    }

    private func stopReading(sessionKey: String) {
        guard var entry = tracked[sessionKey] else { return }
        entry.tailTask?.cancel()
        entry.tailTask = nil
        tracked[sessionKey] = nil
    }

    /// Test observation surface: whether the session is currently in the live tracked set / GUI-only tracked set.
    func isTracked(sessionKey: String) -> Bool {
        tracked[sessionKey] != nil
    }

    func isTrackingGuiOnly(sessionKey: String) -> Bool {
        trackedGuiOnly[sessionKey] != nil
    }

    /// Source-side end (file vanished): stop reading and send ended to the reduction layer.
    private func endTrackedSession(sessionKey: String, now: Date) {
        guard tracked[sessionKey] != nil else { return }
        stopReading(sessionKey: sessionKey)
        batchesContinuation.yield([Self.endedObservation(sessionKey, now: now)])
    }

    // MARK: - Tail subscription (line-increment consumption)

    private func startTail(sessionKey: String, transcriptURL: URL) {
        let startOffset = ClaudeTranscriptMeta.replayStartOffset(in: transcriptURL)
        let increments = tailPool.increments(for: transcriptURL, startingAt: startOffset)
        let task = Task { [weak self] in
            for await increment in increments {
                guard let self else { return }
                let now = self.clock()
                await self.consume(lines: increment.lines, sessionKey: sessionKey, now: now)
                await self.reconcileReplyWait(sessionKey: sessionKey, now: now)
            }
            // A consumer-initiated stop (stop / eviction / shutdown) does not count as file vanished.
            guard !Task.isCancelled else { return }
            await self?.handleTailEnded(sessionKey: sessionKey)
        }
        tracked[sessionKey]?.tailTask = task
        tracked[sessionKey]?.replyWait.restartReplay()
    }

    /// Line increments → parser → observation batch (one batch per session; the reducer is idempotent, and batch boundaries across sessions
    /// carry no semantics).
    private func consume(lines: [String], sessionKey: String, now: Date) {
        guard var updated = tracked[sessionKey] else { return }
        let sessionID = SessionID(product: .claudeCode, productSessionID: sessionKey)
        var batch: [AgentObservation] = []
        for line in lines {
            let output = ClaudeTranscriptParser.parse(
                line: line,
                sessionID: sessionID,
                observedAt: now,
                currentTurnKey: updated.currentTurnKey
            )
            batch.append(contentsOf: output.observations)
            updated.replyWait.read(output, previousTurnKey: updated.currentTurnKey)
            if let turnKey = output.turnKeyUpdate {
                updated.currentTurnKey = turnKey
            }
            if output.leavesTurn { updated.currentTurnKey = nil }
            if let title = output.titleUpdate, title != updated.title {
                updated.title = title
                batch.append(Self.descriptorUpdate(sessionID, title: title, cwd: nil, now))
            }
            if let cwd = output.cwdUpdate, cwd != updated.cwd {
                updated.cwd = cwd
                batch.append(Self.descriptorUpdate(sessionID, title: nil, cwd: cwd, now))
            }
        }
        tracked[sessionKey] = updated
        if !batch.isEmpty {
            batchesContinuation.yield(batch)
        }
    }

    // MARK: - Reply wait

    /// Re-decides the session's reply wait (`ClaudeReplyWaitTracker`) after a transcript batch or a GUI list delivery.
    /// The list entry is read first: the tail can advance the tracked state and eviction can drop it during that read.
    private func reconcileReplyWait(sessionKey: String, now: Date) async {
        let entry = await guiSessionEntry(forCliSessionID: sessionKey)
        guard var session = tracked[sessionKey] else { return }
        // Only a listed conversation can be in front, so one the list has not delivered yet is read once it has.
        if let entry, let reply = session.replyWait.takeUnreadTurnEnd(currentTurnKey: session.currentTurnKey) {
            tracked[sessionKey] = session
            let sight = await conversationSight(entry.sessionID)
            // The read suspends: the tracker takes the answer only for the reply it was asked for, and the wait is
            // decided again from what the transcript and the list say now.
            tracked[sessionKey]?.replyWait.noteSight(sight, replyLineID: reply)
            return await reconcileReplyWait(sessionKey: sessionKey, now: now)
        }
        let sessionID = SessionID(product: .claudeCode, productSessionID: sessionKey)
        let batch = session.replyWait.reconcile(entry, currentTurnKey: session.currentTurnKey, sessionID: sessionID, now: now)
        tracked[sessionKey] = session
        if !batch.isEmpty { batchesContinuation.yield(batch) }
    }

    /// Claude came to the front, which by itself stamps nothing in the list. Each reply still waiting is looked for, the
    /// newest first, until one is in front: only one conversation can be. A Claude that answers slowly ends the round.
    private func rereadWaitingReplies() async {
        let waiting = tracked.compactMap { sessionKey, session in
            session.replyWait.unseenReply(currentTurnKey: session.currentTurnKey).map { (sessionKey: sessionKey, reply: $0) }
        }.sorted { $0.reply.repliedAt > $1.reply.repliedAt }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        for (sessionKey, reply) in waiting {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
            guard let entry = await guiSessionEntry(forCliSessionID: sessionKey),
                  await conversationSight(entry.sessionID) == .inFront, !Task.isCancelled else { continue }
            tracked[sessionKey]?.replyWait.noteSight(.inFront, replyLineID: reply.lineID)
            return await reconcileReplyWait(sessionKey: sessionKey, now: clock())
        }
    }
}

// MARK: - RolloutSessionLocationSource

extension ClaudeTranscriptIngress {
    /// Currently tracked session → file path (activity judgment scope).
    /// CLI transcript first; GUI-only sessions are completed with the GUI session file path.
    public func mappedRolloutFiles() async -> [SessionID: URL] {
        var result: [SessionID: URL] = [:]
        for (sessionKey, entry) in tracked {
            result[SessionID(product: .claudeCode, productSessionID: sessionKey)] = entry.fileURL
        }
        for (sessionKey, guiOnly) in trackedGuiOnly {
            result[SessionID(product: .claudeCode, productSessionID: sessionKey)] = guiOnly.fileURL
        }
        return result
    }
}
