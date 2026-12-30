import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

extension AgentObservationReducer {
    // MARK: - Activity-level observations

    static func reduceActivity(
        _ observation: AgentObservation,
        turnKey: String,
        activityObs: TurnActivityObservation,
        presence: AgentPresence,
        observationState: SessionObservationState,
        in registry: AgentPresenceIndex
    ) -> AgentObservationReduction {
        let turnID = TurnID(sessionID: observation.sessionID, turnKey: turnKey)

        guard let turn = presence.turns[turnID] else {
            return ignore(observation, reason: .turnNotCurrent, in: registry)
        }

        let isTerminalTurn = turn.state.isTerminal
        let activityID = activityID(for: activityObs, turnID: turnID)
        let existsInLog = turn.activityLog.contains(activityID: activityID)
        let isTerminalUpdate = activityObs.isTerminalUpdate

        if isTerminalTurn {
            if isTerminalUpdate && !existsInLog {
                return ignore(observation, reason: .activityStartMissing, in: registry)
            }
            // Late terminal activity fills in history (design/reduction.md "Activity"): when the turn is terminal,
            // a late .ended / .failed of an existing tool is let through, for the merge rules to handle (for example,
            // the .aborted placeholder produced by force-close is refined by the real terminal state), and it closes a
            // plan approval the completed turn kept. A new activity start is still rejected, and so is every user-input
            // update but those of a reply wait (`acceptsAfterTurnEnd`).
            if case .tool = activityObs, isTerminalUpdate, existsInLog {
                // fall through to reduceTool
            } else if case .userInput(let uiObs) = activityObs,
                      Self.acceptsAfterTurnEnd(uiObs, turn: turn) {
                // fall through to reduceUserInput
            } else {
                return ignore(observation, reason: .turnAlreadyTerminal, in: registry)
            }
        }

        switch activityObs {
        case .tool(let toolObs):
            return reduceTool(
                observation, turnID: turnID, toolObs: toolObs,
                turn: turn, observationState: observationState,
                presence: presence, in: registry
            )
        case .userInput(let uiObs):
            return reduceUserInput(
                observation, turnID: turnID, uiObs: uiObs,
                turn: turn, observationState: observationState,
                presence: presence, in: registry
            )
        }
    }

    /// A reply wait: the agent ended its turn waiting for the user's reply, asked as a user action on the completed turn
    /// under a reply-wait key (design/reduction.md "How a turn ends"). The turn's end and the session's end do not answer
    /// it; the user seeing it does (`UserInputResolution.seen`). Any other user action there, such as an MCP request that
    /// arrives late, is none.
    static func isReplyWait(_ id: UserInputID, on turn: Turn) -> Bool {
        guard case .completed = turn.state else { return false }
        return id.kind == .userAction && id.requestKey.hasPrefix(UserActionRequest.replyWaitKeyPrefix)
    }

    /// The user-input updates a terminal turn still takes: a reply wait, and its resolution while it is pending.
    static func acceptsAfterTurnEnd(_ uiObs: UserInputActivityObservation, turn: Turn) -> Bool {
        let id = UserInputID(turnID: turn.id, kind: uiObs.kind, requestKey: uiObs.requestKey)
        guard isReplyWait(id, on: turn) else { return false }
        switch uiObs.update {
        case .requested:
            return true
        case .resolved:
            return turn.activityLog.findUserInput(activityID: id.activityID)?.isPending == true
        case .questionAnswers:
            return false
        }
    }

    static func reduceTool(
        _ observation: AgentObservation,
        turnID: TurnID,
        toolObs: ToolActivityObservation,
        turn: Turn,
        observationState: SessionObservationState,
        presence: AgentPresence,
        in registry: AgentPresenceIndex
    ) -> AgentObservationReduction {
        let activityID = TurnActivityID(turnID: turnID, kind: .tool, activityKey: toolObs.activityKey)

        switch toolObs.update {
        case .started(let operation):
            if let existing = turn.activityLog.findTool(activityID: activityID) {
                guard existing.operation == operation else {
                    return reject(observation, reason: .activityIdentityConflict(activityID), in: registry)
                }
                return commitTool(
                    observation, tool: existing, turn: turn, observationState: observationState,
                    presence: presence, changed: false, clearStashedTerminal: false,
                    stashedKey: activityID, in: registry
                )
            }
            let stashed = observationState.turnStates[turnID]?.terminalsWaitingForStart[activityID]
            let state: ExecutionActivityState = stashed ?? .running
            // Permission→Tool back-pointer: a hook approval bound to this tool has requestKey == activityKey.
            let boundApprovalID = UserInputID(turnID: turnID, kind: .approval, requestKey: toolObs.activityKey)
            let approvalRequestID: UserInputID? =
                turn.activityLog.findUserInput(activityID: boundApprovalID.activityID) != nil ? boundApprovalID : nil
            let tool = ToolActivity(
                id: activityID, startedAt: observation.occurredAt,
                operation: operation, approvalRequestID: approvalRequestID, state: state
            )
            return commitTool(
                observation, tool: tool, turn: turn, observationState: observationState,
                presence: presence, changed: true, clearStashedTerminal: true,
                stashedKey: activityID, in: registry
            )

        case .ended:
            return applyToolTerminal(
                observation, activityID: activityID, turn: turn,
                terminal: .ended(at: observation.occurredAt),
                observationState: observationState, presence: presence,
                in: registry
            )

        case .failed(let text):
            return applyToolTerminal(
                observation, activityID: activityID, turn: turn,
                terminal: .failed(at: observation.occurredAt, summary: text),
                observationState: observationState, presence: presence,
                in: registry
            )
        }
    }

    static func applyToolTerminal(
        _ observation: AgentObservation,
        activityID: TurnActivityID,
        turn: Turn,
        terminal: ExecutionActivityState,
        observationState: SessionObservationState,
        presence: AgentPresence,
        in registry: AgentPresenceIndex
    ) -> AgentObservationReduction {
        if let existing = turn.activityLog.findTool(activityID: activityID) {
            let merged = existing.state.merging(terminal)
            guard merged != existing.state else {
                return ignore(observation, reason: .duplicate, in: registry)
            }
            let tool = existing.withState(merged)
            return commitTool(
                observation, tool: tool, turn: turn, observationState: observationState,
                presence: presence, changed: true, clearStashedTerminal: false,
                stashedKey: activityID, in: registry
            )
        }
        return stashTerminal(
            observation, activityID: activityID, terminal: terminal,
            turnID: turn.id, observationState: observationState, presence: presence,
            in: registry
        )
    }

    static func commitTool(
        _ observation: AgentObservation,
        tool: ToolActivity,
        turn: Turn,
        observationState: SessionObservationState,
        presence: AgentPresence,
        changed: Bool,
        clearStashedTerminal: Bool,
        stashedKey: TurnActivityID,
        in registry: AgentPresenceIndex
    ) -> AgentObservationReduction {
        var log = turn.activityLog
        log.upsert(.tool(tool))

        // A finished tool closes every pending request it gates (design/reduction.md "Requests"); a running one closes
        // nothing. A request that has not appeared yet gets no tombstone: a tool start can precede a still-blocking
        // permission request.
        var drainIDs: Set<UserInputID> = []
        if tool.state.isTerminal {
            drainIDs = log.resolvePendingUserInputs(at: observation.occurredAt) {
                $0.gatingToolActivityKey == tool.id.activityKey
            }
        }

        var nextTurn = turn
        nextTurn.activityLog = log
        if case .working(let last) = nextTurn.state {
            nextTurn.state = .working(lastActivityAt: max(last, observation.occurredAt))
        }
        var state = observationState
        if clearStashedTerminal {
            state.turnStates[turn.id]?.terminalsWaitingForStart.removeValue(forKey: stashedKey)
        }
        state = advanceClock(observation, state: state)

        var effects: [AgentMonitorEffect] = []
        if !drainIDs.isEmpty { effects.append(.drainResponseRoutes(requestIDs: drainIDs)) }

        return commit(
            observation,
            presence: presence.replacingTurn(nextTurn),
            observationState: state,
            changed: changed || !drainIDs.isEmpty,
            in: registry,
            extraEffects: effects
        )
    }

    static func stashTerminal(
        _ observation: AgentObservation,
        activityID: TurnActivityID,
        terminal: ExecutionActivityState,
        turnID: TurnID,
        observationState: SessionObservationState,
        presence: AgentPresence,
        in registry: AgentPresenceIndex
    ) -> AgentObservationReduction {
        var state = observationState
        guard var turnState = state.turnStates[turnID] else {
            return ignore(observation, reason: .turnNotCurrent, in: registry)
        }
        turnState.terminalsWaitingForStart[activityID] = terminal
        state.turnStates[turnID] = turnState
        state = advanceClock(observation, state: state)
        return commit(
            observation,
            presence: presence,
            observationState: state,
            changed: true,
            in: registry
        )
    }

    // MARK: - Activity ID extraction

    static func activityID(
        for activityObs: TurnActivityObservation,
        turnID: TurnID
    ) -> TurnActivityID {
        switch activityObs {
        case .tool(let toolObs):
            return TurnActivityID(turnID: turnID, kind: .tool, activityKey: toolObs.activityKey)
        case .userInput(let uiObs):
            return UserInputID(turnID: turnID, kind: uiObs.kind, requestKey: uiObs.requestKey).activityID
        }
    }
}
