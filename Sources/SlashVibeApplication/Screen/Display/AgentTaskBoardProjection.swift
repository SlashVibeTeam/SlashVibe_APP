import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

public struct AgentTaskBoardProjection: Sendable {
    public static let maximumTaskCount = 20

    private let readyCompletionAfter: Date
    private let ordering: AgentSessionOrdering
    private let memory: SessionListOrderingMemory
    private let frozen: Bool

    /// - Parameters:
    ///   - memory: ordering memory (freshness, effective activity, device-read, debounce); defaults to empty, i.e. the initial order.
    ///   - frozen: the user is browsing on the device: sessions already in the list keep their last position, and only new sessions are inserted (safe refresh point).
    public init(readyCompletionAfter: Date = .distantPast, ordering: AgentSessionOrdering = .default,
                memory: SessionListOrderingMemory = SessionListOrderingMemory(startedAt: .distantFuture),
                frozen: Bool = false) {
        self.readyCompletionAfter = readyCompletionAfter
        self.ordering = ordering
        self.memory = memory
        self.frozen = frozen
    }

    // Replay can arrive after connection; completion event time defines history.
    private func screenStatus(for presence: AgentPresence) -> PresenceStatus {
        if presence.status == .completed,
           let endedAt = Self.completionDate(of: presence),
           endedAt <= readyCompletionAfter || presence.currentMainTurn?.activityLog.isReplyWaitSeen == true {
            return .ready // Domain ready maps to Screen IDLE, not Screen READY.
        }
        return presence.status
    }

    public func makeTaskBoard(
        from snapshot: AgentMonitorSnapshot,
        selectedCardID: String? = nil,
        previousOrder: [String] = [],
        questionProgressByCardID: [String: ScreenQuestionProgress] = [:],
        generatedAt: Date = Date()
    ) -> TaskBoardSnapshot {
        // Which agents the dashboard shows is an explicit mapping per agent (showsOnBoard); an agent that leaks past it anyway
        // crashes in providerCode(for:), which exposes the broken contract.
        let presences = snapshot.presences.values
            .filter { $0.currentMainTurn != nil && Self.showsOnBoard($0.id.product) }
        // First order all sessions by the chosen policy, then take the first maximumTaskCount (cutting before ordering would cut off fresh-group members).
        let visible = visibleSessions(presences, previousOrder: previousOrder, now: generatedAt)
        let stableSelection = selectedCardID.flatMap { selected in
            visible.contains(where: { Self.cardID(for: $0.id) == selected }) ? selected : nil
        } ?? visible.first.map { Self.cardID(for: $0.id) }

        let cards = visible.map { presence in
            let cardID = Self.cardID(for: presence.id)
            return makeCard(
                from: presence,
                isSelected: cardID == stableSelection,
                questionProgress: questionProgressByCardID[cardID],
                generatedAt: generatedAt
            )
        }
        return TaskBoardSnapshot(
            cards: cards,
            hiddenCount: max(0, presences.count - cards.count),
            selectedCardID: stableSelection,
            generatedAt: generatedAt
        )
    }

    private func makeCard(
        from presence: AgentPresence,
        isSelected: Bool,
        questionProgress: ScreenQuestionProgress?,
        generatedAt: Date
    ) -> TaskCardSnapshot {
        let turn = presence.currentMainTurn!
        let state = Self.boardState(for: screenStatus(for: presence))
        let prompt = turn.taskPrompt ?? ""
        // If there is a rewritten short text use it (original reply → short text); otherwise it is the original reply.
        let completion = Self.completionText(from: turn.state) ?? ""
        let progress = progressText(for: presence, completion: completion)
        var interaction = Self.interaction(
            for: presence,
            questionProgress: questionProgress
        )
        // A Mac-only prompt still owns the local keys until the user explicitly opens the app.
        if interaction?.kind == .hostHandoff, state == .input || state == .approve {
            interaction?.waiting?.metadata = TaskCardWaitingMetadata(
                index: 1, total: 1, canSkip: false, canOpen: presence.jumpAnchor != nil, completingOnMac: false)
        }
        // The terminal-state duration is fixed at the round-end event accepted by the host app; a refreshed snapshot cannot keep accumulating.
        let elapsedThrough: Date
        switch turn.state {
        case .working:
            elapsedThrough = generatedAt
        case .completed(let completion), .failed(let completion), .aborted(let completion):
            elapsedThrough = completion.endedAt
        }
        return TaskCardSnapshot(
            id: Self.cardID(for: presence.id),
            providerCode: Self.providerCode(for: presence),
            title: Self.visibleText(presence.session.title)
                ?? Self.visibleText(turn.taskPrompt)
                ?? Self.fallbackTitle(for: presence.id.product),
            boardState: state,
            progressText: progress,
            promptText: prompt,
            replyText: completion,
            interaction: interaction,
            elapsedSeconds: max(0, Int(elapsedThrough.timeIntervalSince(turn.startedAt))),
            isSelected: isSelected,
            agentProduct: presence.id.product
        )
    }

    private static func completionDate(of presence: AgentPresence) -> Date? {
        guard let turn = presence.currentMainTurn else { return nil }
        switch turn.state {
        case .completed(let completion), .failed(let completion), .aborted(let completion):
            return completion.endedAt
        case .working:
            return nil
        }
    }

    /// Each session contributes one key. Comparing two keys must never walk
    /// either turn's activity log or rebuild its input inbox.
    private struct RankedSession {
        let index: Int
        let cardID: String
        let previousRank: Int
        let tier: Int
        let date: Date

        func precedes(_ other: Self) -> Bool {
            if tier != other.tier { return tier < other.tier }
            if date != other.date { return date > other.date }
            if previousRank != other.previousRank { return previousRank < other.previousRank }
            return cardID < other.cardID
        }
    }

    private func visibleSessions(
        _ presences: [AgentPresence],
        previousOrder: [String],
        now: Date
    ) -> [AgentPresence] {
        let rank = Dictionary(previousOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered = presences.enumerated().map { index, presence in
            let cardID = Self.cardID(for: presence.id)
            let tier: Int
            let date: Date
            switch ordering {
            case .needsYouFirst:
                tier = attentionTier(of: presence, now: now)
                date = memory.effectiveActivity(of: presence)
            case .freshness:
                let trigger = memory.freshTrigger(cardID: cardID)
                tier = trigger == nil ? 1 : 0
                date = trigger ?? memory.effectiveActivity(of: presence)
            case .newestResponse:
                tier = 0
                date = memory.recentKey(of: presence)
            }
            return RankedSession(index: index, cardID: cardID, previousRank: rank[cardID] ?? .max, tier: tier, date: date)
        }
        ordered.sort { $0.precedes($1) }
        if frozen && !previousOrder.isEmpty {
            // Keep new sessions at their ranked positions. Fill the remaining
            // slots with surviving rows in the order the user was browsing.
            let slots = ordered.indices.filter { ordered[$0].previousRank != .max }
            let held = slots.map { ordered[$0] }.sorted { $0.previousRank < $1.previousRank }
            for (slot, row) in zip(slots, held) { ordered[slot] = row }
        }
        return ordered.prefix(Self.maximumTaskCount).map { presences[$0.index] }
    }

    /// Tier: 0 ERROR, 1 WAITING, 2 READY, 3 WORKING, 4 IDLE, 5 UNKNOWN (stopped, result unknown).
    /// Seen on the device counts as handled: ERROR and READY stay in place for `SessionListOrderingMemory.readHold`
    /// after this round's result was seen, then drop to IDLE. A reply wait drops the same way: the Screen reports it seen,
    /// and its turn then reads as IDLE. Every other WAITING stays until answered.
    private func attentionTier(of presence: AgentPresence, now: Date) -> Int {
        switch screenStatus(for: presence) {
        case .failed: return isViewedOnDevice(presence, now: now) ? 4 : 0
        case .needsApproval, .needsAnswer: return 1
        case .completed: return isViewedOnDevice(presence, now: now) ? 4 : 2
        case .working: return 3
        case .ready: return 4
        case .aborted: return 5
        }
    }

    private func isViewedOnDevice(_ presence: AgentPresence, now: Date) -> Bool {
        guard let endedAt = Self.completionDate(of: presence) else { return false }
        return memory.isViewedOnDevice(presence, completedAt: endedAt, now: now)
    }

    static func cardID(for id: SessionID) -> String {
        "\(productKey(id.product)):\(id.productSessionID)"
    }

    static func jumpAnchor(
        forTaskID taskID: UInt64,
        in snapshot: AgentMonitorSnapshot
    ) -> JumpAnchor? {
        let matches = snapshot.presences.values.filter {
            $0.currentMainTurn != nil
                && TaskCardInteractionIdentifiers.taskID(for: cardID(for: $0.id)) == taskID
        }
        guard matches.count == 1 else { return nil }
        return matches[0].jumpAnchor
    }

    private static func boardState(for status: PresenceStatus) -> BoardState {
        switch status {
        case .needsApproval: .approve
        case .needsAnswer: .input
        case .working: .run
        case .completed: .check
        case .failed: .error
        case .aborted, .ready: .idle
        }
    }

    private func progressText(for presence: AgentPresence, completion: String) -> String {
        if !presence.inputInbox.pendingPlanApprovals.isEmpty {
            return "Plan complete · approve on Mac"
        }
        if let approval = presence.inputInbox.pendingApprovals.first {
            return approval.prompt.reason ?? "Approval required"
        }
        if let action = presence.inputInbox.pendingUserActions.first {
            return action.prompt.message
        }
        if let question = presence.inputInbox.nextQuestion {
            return Self.firstUnansweredQuestion(in: question, inbox: presence.inputInbox)?.text ?? "Input required"
        }
        if let progress = presence.currentMainTurn?.progress?.text { return progress }
        if !completion.isEmpty { return completion }
        switch screenStatus(for: presence) {
        case .working: return "Working"
        case .completed: return "Ready"
        case .failed: return "Failed"
        case .aborted: return "Stopped"
        case .ready: return "Idle"
        case .needsApproval: return "Approval required"
        case .needsAnswer: return "Input required"
        }
    }

    private static func completionText(from state: TurnState) -> String? {
        switch state {
        case .completed(let completion), .failed(let completion), .aborted(let completion):
            completion.text
        case .working:
            nil
        }
    }

    private static func visibleText(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}
