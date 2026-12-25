import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Zombie-turn check (content layer, design/perception.md "Zombie-turn check"): when a probe reports
/// a "(re)bind" fact and the agent process recorded on a working turn is dead (no such pid, or the pid
/// has been reused by a new process) → end this turn by reusing `.aborted`. Subagent turns are checked like the main
/// turn: their pending requests keep the card waiting, and a new main turn does not replace them.
///
/// Division of labor between trigger and criterion: the probe axis only reports binding facts (`PresenceReducer.Ingestion.boundHost`
/// — the same check at three places: first bind / revival / identity change); this reducer holds the death-judgment invariant — a death judgment is
/// a direct observation of the process record on the turn × the kernel process table, involves no event clock, and has no
/// comparison relationship with the host binding identity (the cross-holding scenario of GUI binding + CLI execution is structurally correct).
/// A death judgment only touches content (turn end handling + pending wrap-up), not presence: session presence
/// refreshes as usual with held contact, and revival is given directly by the presence fold's computed criterion (perception.md "Revoking an end").
///
/// A turn with no process record (`executor` nil — non-hook source or ancestry unavailable) is not judged dead: the fallback relies on
/// a new main turn start replacing the old main turn and the session-level presence facts being cleared. A query `unknown` (a query failure is indistinguishable from the process
/// not existing) is conservatively skipped.
///
/// Idempotent: after a death judgment the turn is terminal and no longer matches working. The resulting completion notification is
/// decided by `SessionVisibilityEffectGate` whether to let through (a death judgment during hiding is not news).
enum ZombieTurnReducer {

    static func reduce(
        update: SessionLivenessEvent,
        in registry: AgentPresenceIndex,
        launchTimeOf: (Int32) -> ProcessLaunchTimeQuery
    ) -> AgentMonitorReduction? {
        guard let record = registry[update.sessionID] else { return nil }
        var presence = record.presence
        var observationState = record.state
        var drainedRequestIDs: Set<UserInputID> = []
        var endedTurns: [Turn] = []

        for turn in record.presence.turns.values {
            guard case .working(let lastActivityAt) = turn.state,
                  let executor = turn.executor,
                  isRunning(executor, launchTimeOf: launchTimeOf) == false,
                  let result = TurnTerminationReducer.terminalize(
                      turnID: turn.id,
                      outcome: .aborted,
                      completionText: nil,
                      // An orphaned subagent is not new activity: ending it now would bring an old session back on screen.
                      endedAt: turn.isSubagent ? lastActivityAt : update.checkedAt,
                      priority: ObservationPriority(
                          occurredAt: update.checkedAt,
                          evidence: .persistedRecord
                      ),
                      presence: presence,
                      observationState: observationState
                  ) else {
                continue
            }
            presence = result.presence
            observationState = result.observationState
            drainedRequestIDs.formUnion(result.drainedRequestIDs)
            endedTurns.append(turn)
        }
        guard !endedTurns.isEmpty else { return nil }

        var effects: [AgentMonitorEffect] = []
        if !drainedRequestIDs.isEmpty {
            effects.append(.drainResponseRoutes(requestIDs: drainedRequestIDs))
        }
        if endedTurns.contains(where: { $0.parentTurnID == nil }) {
            effects.append(.upsertCompletion(presence: presence))
        }

        var next = registry
        next.upsert(presence: presence, state: observationState)
        return AgentMonitorReduction(registry: next, effects: effects)
    }

    /// Whether the process recorded on a turn still runs; nil when that cannot be told (no recorded launch time, or a failed
    /// query). A pid now used by another process is not running.
    static func isRunning(
        _ executor: AncestorProcess,
        launchTimeOf: (Int32) -> ProcessLaunchTimeQuery
    ) -> Bool? {
        guard let stamped = executor.launchTime else { return nil }
        switch launchTimeOf(executor.pid) {
        case .alive(let current):
            return current == stamped
        case .unknown:
            return nil
        case .gone:
            return false
        }
    }
}
