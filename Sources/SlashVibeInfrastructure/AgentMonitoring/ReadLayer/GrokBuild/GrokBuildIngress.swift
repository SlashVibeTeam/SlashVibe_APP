import Foundation
import SlashVibeDomain

/// Grok Build's persisted integration (design/agents/grok-build.md "Discovery", "Record reading"): the live-session registry
/// (`active_sessions.json`, read through `GrokBuildReachabilityDetector`) and the session directories (`summary.json` for the title,
/// `updates.jsonl` followed for the turns). The engine's 3s tick calls `tick()`.
///
/// - Discovery: only a registry entry that the process it records still holds, and only with activity inside the window. A
///   discovery is a claim: a terminal anchor when the pid leads to one, else "held without an anchor".
/// - Reading: a new session is read from the start of its last user message line (the current turn), then only what is appended.
///   Reading stops when no TUI holds the session any more; once one holds it again (a resume in another TUI) the current turn is
///   read again from its start. A process whose state cannot be read changes nothing.
/// - Turns: the key is the line's `_meta.promptId`. A user message line without a key holds its prompt until the next line with a
///   new key opens the turn. `turn_completed` ends the turn: `end_turn` completed, `cancelled` aborted, anything else failed.
/// - Drift (design/read-layer.md "Drift Contract for Private-Contract Resources"): an unreadable registry means no discovery this
///   round and the tracked sessions stay; an unreadable `summary.json` skips that session; a line of `updates.jsonl` without its
///   required fields stops reading that session. Each is logged as `grok_build_format_mismatch`, once per reason.
/// - Credential files (`auth.json`, `agent_id`) are never read, and nothing under `$GROK_HOME` is written.
public actor GrokBuildIngress: PersistedSessionOwner {

    public nonisolated let batches: AsyncStream<[AgentObservation]>
    private let continuation: AsyncStream<[AgentObservation]>.Continuation

    /// Whether a TUI held the session in the last round.
    private enum Holding: Equatable {
        case held
        /// The registry lists it, and its process state cannot be read: neither held nor released.
        case unknown
        /// The entry is gone, its process exited, or its pid was reused.
        case released
    }

    private struct Tracked {
        var directory: URL
        var title: String?
        var lastActivityAt: Date?
        var summaryModifiedAt: Date?
        var holding: Holding
        var tail: Task<Void, Never>?
        /// The generation of the current tail: the late end of a cancelled tail must not clear a newer one.
        var tailGeneration = 0
        var stopped = false
        var turnKey: String?
        var turnClosed = false
        var pendingPrompt: String?
        var progress: String?
        var seenTurnKeys: [String] = []

        var updatesURL: URL { directory.appendingPathComponent("updates.jsonl") }
    }

    private let home: URL
    private let reachability: GrokBuildReachabilityDetector
    private let tailPool: any FileTailSource
    private let anchorForPID: @Sendable (Int32) -> JumpAnchor?
    private let admission: SessionFreshnessPolicy
    private let clock: @Sendable () -> Date
    private let fileManager: FileManager

    private var tracked: [String: Tracked] = [:]
    private var loggedFailures: Set<String> = []
    private var isStarted = false
    private var isShutdown = false

    public init(
        home: URL,
        reachability: GrokBuildReachabilityDetector,
        tailPool: any FileTailSource,
        anchorForPID: @escaping @Sendable (Int32) -> JumpAnchor? = { _ in nil },
        admission: SessionFreshnessPolicy = SessionFreshnessPolicy(),
        clock: @escaping @Sendable () -> Date = Date.init,
        fileManager: FileManager = .default
    ) {
        self.home = home
        self.reachability = reachability
        self.tailPool = tailPool
        self.anchorForPID = anchorForPID
        self.admission = admission
        self.clock = clock
        self.fileManager = fileManager
        (batches, continuation) = AsyncStream.makeStream(of: [AgentObservation].self)
    }

    // MARK: - Lifecycle

    public func activate() async {
        if isShutdown {
            preconditionFailure("activate() after shutdown(): ingress has terminated and cannot be revived")
        }
        isStarted = true
    }

    /// Gate deactivated: stop reading and forget the tracked sessions. On resume the registry discovers them again; lines written
    /// meanwhile are not delivered.
    public func deactivate() async {
        isStarted = false
        stopAllTails()
        tracked.removeAll()
    }

    public func shutdown() async {
        guard !isShutdown else { return }
        isShutdown = true
        isStarted = false
        stopAllTails()
        tracked.removeAll()
        continuation.finish()
    }

    // MARK: - Read tick

    public func tick() async {
        guard isStarted, !isShutdown else { return }
        let now = clock()
        let facts = await reachability.snapshot()
        switch facts.registry {
        case .read, .missing:
            break
        case .unreadable(let reason):
            logFormatMismatch(source: "active_sessions.json", reason: reason)
            return
        case .notRead:
            return
        }
        var batch: [AgentObservation] = []
        for entry in facts.registry.value ?? [] where tracked[entry.sessionID] == nil {
            let decision = await SessionAdmission.decide(isTracked: false) { facts.agentProgramRunning }
            guard decision == .discover, case .read(let holder?) = facts.holding(of: entry.sessionID) else { continue }
            batch += discover(holder, now: now)
        }
        for sessionID in Array(tracked.keys) {
            batch += refresh(sessionID: sessionID, holding: Self.holding(facts.holding(of: sessionID)), now: now)
        }
        if !batch.isEmpty { continuation.yield(batch) }
    }

    private static func holding(_ read: AgentRead<GrokBuildReachabilityDetector.Holder?>) -> Holding {
        switch read {
        case .read(let holder): holder == nil ? .released : .held
        case .missing: .released
        case .unreadable, .notRead: .unknown
        }
    }

    // MARK: - PersistedSessionOwner

    /// The gate of discovery and eviction (design/agents/grok-build.md "Discovery"): no TUI holds a session.
    public func isAgentProgramRunning() async -> Bool {
        await reachability.snapshot().agentProgramRunning
    }

    /// Tracked sessions. Empty while deactivated or terminated: the eviction round is registered globally by the engine and does not
    /// start or stop with the plane, and an empty set is what keeps that round idle and probe-free after the provider is turned off.
    public func trackedActivities() async -> [TrackedActivity] {
        guard isStarted, !isShutdown else { return [] }
        return tracked.map { TrackedActivity(sessionID: Self.sessionID($0.key), lastActivityAt: $0.value.lastActivityAt) }
    }

    /// Over-age stop: stop reading the session and drop it. Nothing reaches the reduction layer; the shared eviction round decides
    /// which sessions this is called for.
    public func stopTracking(_ sessionID: SessionID) async {
        tracked[sessionID.productSessionID]?.tail?.cancel()
        tracked[sessionID.productSessionID] = nil
    }

    /// Every tracked session with its `updates.jsonl`, whether or not the file exists yet: the liveness evidence covers them all.
    public func mappedRolloutFiles() async -> [SessionID: URL] {
        var files: [SessionID: URL] = [:]
        for (sessionID, entry) in tracked { files[Self.sessionID(sessionID)] = entry.updatesURL }
        return files
    }

    // MARK: - Discovery and refresh

    private func discover(_ holder: GrokBuildReachabilityDetector.Holder, now: Date) -> [AgentObservation] {
        let entry = holder.entry
        guard let directory = GrokBuildSessionStore.sessionDirectory(
            home: home, sessionID: entry.sessionID, cwd: entry.cwd, fileManager: fileManager) else { return [] }
        let summary: GrokBuildSessionSummary?
        do {
            summary = try GrokBuildSessionStore.readSummary(in: directory, fileManager: fileManager)
        } catch {
            logFormatMismatch(source: "summary.json", error)
            return []
        }
        // A TUI that has just opened and has not been sent a prompt has no `summary.json` yet: the next round decides again.
        guard let summary, !summary.isHidden else { return [] }
        let activity = summary.lastActiveAt ?? entry.openedAt
        guard admission.windowEligible(activity, missing: .admit, now: now) else { return [] }

        var record = Tracked(directory: directory, holding: .held)
        record.title = summary.title
        record.lastActivityAt = activity
        record.summaryModifiedAt = modificationDate(directory.appendingPathComponent("summary.json"))
        tracked[entry.sessionID] = record
        ensureTail(sessionID: entry.sessionID)

        let workingDirectory = summary.cwd ?? entry.cwd
        let claim = AgentPresenceClaim(
            sessionID: Self.sessionID(entry.sessionID),
            operability: anchorForPID(entry.pid).map { .anchorable($0) } ?? .heldWithoutAnchor,
            descriptor: (record.title != nil || workingDirectory != nil)
                ? SessionDescriptorObservation(title: record.title, workingDirectory: workingDirectory) : nil,
            surface: .cli,
            occurredAt: activity ?? now
        )
        return claim.persistedObservations(observedAt: now)
    }

    private func refresh(sessionID: String, holding: Holding, now: Date) -> [AgentObservation] {
        guard var entry = tracked[sessionID] else { return [] }
        let wasReleased = entry.holding == .released
        entry.holding = holding
        switch holding {
        case .released:
            tracked[sessionID] = entry
            stopTail(sessionID: sessionID)
            return []
        case .unknown:
            // Neither stop nor start reading until the holding is known again.
            tracked[sessionID] = entry
            return []
        case .held:
            if wasReleased {
                // Reopened in a TUI (a resume): read the current turn again from its start.
                entry.stopped = false
                entry.turnKey = nil
                entry.turnClosed = false
                entry.pendingPrompt = nil
                entry.progress = nil
            }
            tracked[sessionID] = entry
            ensureTail(sessionID: sessionID)
            return refreshTitle(sessionID: sessionID, now: now)
        }
    }

    private func refreshTitle(sessionID: String, now: Date) -> [AgentObservation] {
        guard var entry = tracked[sessionID] else { return [] }
        let modified = modificationDate(entry.directory.appendingPathComponent("summary.json"))
        guard modified != entry.summaryModifiedAt else { return [] }
        entry.summaryModifiedAt = modified
        tracked[sessionID] = entry
        let summary: GrokBuildSessionSummary?
        do {
            summary = try GrokBuildSessionStore.readSummary(in: entry.directory, fileManager: fileManager)
        } catch {
            logFormatMismatch(source: "summary.json", error)
            return []
        }
        guard let title = summary?.title, title != entry.title else { return [] }
        entry.title = title
        tracked[sessionID] = entry
        return [observation(sessionID, at: now, now: now, .session(.descriptor(SessionDescriptorObservation(title: title))))]
    }

    // MARK: - Reading

    /// A new session has no `updates.jsonl` before its first prompt, and the tail pool ends a subscription whose file vanished.
    /// Either way the next round after the file appears subscribes again from the current turn's start; the reducer absorbs the
    /// replayed lines.
    private func ensureTail(sessionID: String) {
        guard var entry = tracked[sessionID], entry.tail == nil, !entry.stopped,
              fileManager.fileExists(atPath: entry.updatesURL.path) else { return }
        let url = entry.updatesURL
        let offset = (try? RolloutFileLocator.lastMatchingLineStart(
            in: url, matching: { GrokBuildUpdatesParser.isUserMessageLine($0) })) ?? nil
        let stream = tailPool.increments(for: url, startingAt: offset ?? 0)
        entry.tailGeneration += 1
        let generation = entry.tailGeneration
        entry.tail = Task { [weak self] in
            for await increment in stream {
                await self?.consume(sessionID: sessionID, lines: increment.lines)
            }
            await self?.tailEnded(sessionID: sessionID, generation: generation)
        }
        tracked[sessionID] = entry
    }

    private func tailEnded(sessionID: String, generation: Int) {
        guard tracked[sessionID]?.tailGeneration == generation else { return }
        tracked[sessionID]?.tail = nil
    }

    private func stopTail(sessionID: String) {
        tracked[sessionID]?.tail?.cancel()
        tracked[sessionID]?.tail = nil
    }

    private func stopAllTails() {
        for entry in tracked.values { entry.tail?.cancel() }
    }

    private func consume(sessionID: String, lines: [String]) {
        guard isStarted, var entry = tracked[sessionID], !entry.stopped else { return }
        let now = clock()
        var batch: [AgentObservation] = []
        for line in lines {
            let parsed: GrokBuildUpdateLine?
            do {
                parsed = try GrokBuildUpdatesParser.parse(line)
            } catch {
                entry.stopped = true
                entry.tail?.cancel()
                entry.tail = nil
                logFormatMismatch(source: "updates.jsonl", error)
                break
            }
            guard let parsed else { continue }
            batch += apply(parsed, sessionID: sessionID, entry: &entry, now: now)
        }
        tracked[sessionID] = entry
        if !batch.isEmpty { continuation.yield(batch) }
    }

    private func apply(
        _ line: GrokBuildUpdateLine, sessionID: String, entry: inout Tracked, now: Date
    ) -> [AgentObservation] {
        let at = line.occurredAt ?? now
        if let occurred = line.occurredAt {
            entry.lastActivityAt = max(entry.lastActivityAt ?? occurred, occurred)
        }
        var batch: [AgentObservation] = []
        func turn(_ key: String, _ observation: TurnObservation) {
            batch.append(self.observation(sessionID, at: at, now: now,
                                          .turn(turnKey: key, parentTurnKey: nil, observation: observation)))
        }
        /// A new key opens a turn when the line is a user message, a prompt waits for its key, or no turn is in progress (a turn
        /// that wakes up on its own has no user message). An unknown key in the middle of a turn is a late line of an older turn.
        func claim(_ key: String?, isUserMessage: Bool = false) {
            guard let key, key != entry.turnKey, !entry.seenTurnKeys.contains(key) else { return }
            guard isUserMessage || entry.pendingPrompt != nil || entry.turnKey == nil || entry.turnClosed else { return }
            entry.turnKey = key
            entry.turnClosed = false
            entry.progress = nil
            entry.seenTurnKeys = Array((entry.seenTurnKeys + [key]).suffix(Self.seenTurnKeyLimit))
            turn(key, .started(TurnStartObservation(taskPrompt: entry.pendingPrompt)))
            entry.pendingPrompt = nil
        }
        switch line.kind {
        case .userMessage(let text):
            // A later chunk of the same turn (same key) does not replace the held prompt.
            if line.promptID == nil || line.promptID != entry.turnKey {
                entry.pendingPrompt = entry.pendingPrompt ?? HookText.sanitized(text)
            }
            claim(line.promptID, isUserMessage: true)
        case .agentMessage(let text):
            claim(line.promptID)
            if let key = entry.turnKey, !entry.turnClosed, line.promptID == nil || line.promptID == key,
               let progress = HookText.sanitized(text), progress != entry.progress {
                entry.progress = progress
                turn(key, .progress(TurnProgressObservation(text: progress)))
            }
        case .other:
            claim(line.promptID)
        case .turnCompleted(let key, let stopReason, let result):
            switch stopReason {
            case "end_turn": turn(key, .completed(TurnCompletionObservation(text: HookText.sanitized(result))))
            case "cancelled": turn(key, .aborted(TurnCompletionObservation(text: HookText.sanitized(result))))
            default: turn(key, .failed(TurnCompletionObservation(text: HookText.sanitized(result) ?? stopReason)))
            }
            if key == entry.turnKey { entry.turnClosed = true }
            if !entry.seenTurnKeys.contains(key) {
                entry.seenTurnKeys = Array((entry.seenTurnKeys + [key]).suffix(Self.seenTurnKeyLimit))
            }
        }
        return batch
    }

    /// The turn keys already opened, so that a late line of an older turn does not open it again.
    private static let seenTurnKeyLimit = 64

    // MARK: - Helpers

    static func sessionID(_ productSessionID: String) -> SessionID {
        SessionID(product: .grokBuild, productSessionID: productSessionID)
    }

    private func observation(_ sessionID: String, at: Date, now: Date, _ payload: AgentObservationPayload) -> AgentObservation {
        AgentObservation(sessionID: Self.sessionID(sessionID), occurredAt: at, observedAt: now,
                         evidence: .persistedRecord, payload: payload)
    }

    private func modificationDate(_ url: URL) -> Date? {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func logFormatMismatch(source: String, _ error: Error) {
        let reason: String = if case GrokBuildFormatError.formatMismatch(let detail) = error {
            detail
        } else {
            String(describing: error)
        }
        logFormatMismatch(source: source, reason: reason)
    }

    private func logFormatMismatch(source: String, reason: String) {
        guard loggedFailures.insert("\(source)|\(reason)").inserted else { return }
        SlashVibeLog.log(
            "grok_build_format_mismatch source=\(source) reason=\(reason)",
            category: .agent,
            level: .error
        )
    }
}
