import Foundation
import SlashVibeDomain

/// Probe entry point (design/perception.md "Bookkeeping",
/// "End and presence contact").
///
/// All presence-side bookkeeping — binding guard, validity period, probe binding, dual judgment clocks, and the wrap-up
/// after each probe — is centralized in `PresenceReducer.ingest(.probe)`. This type only composes:
/// - counts a session with an unanswered request as held while the process running the asking turn is alive
///   (design/perception.md "Unanswered requests"), before the fold sees the probe;
/// - forwards the binding fact reported by the fold to the content axis's zombie-turn check (`ZombieTurnReducer`,
///   design/perception.md "Zombie-turn check");
/// - assembles the user-visible effect gate (`SessionVisibilityEffectGate`): a death judgment during hiding is not news.
///
/// An alive arriving after the end is a revival — holding a contact refresh is the revival, with no dedicated branch needed.
/// (design/perception.md "Revoking an end").
public enum LivenessReducer {

    public static func reduce(
        _ update: SessionLivenessEvent,
        in registry: AgentPresenceIndex,
        launchTimeOf: (Int32) -> ProcessLaunchTimeQuery = { _ in .unknown }
    ) -> AgentMonitorReduction {
        let update = holdingOpenRequest(update, in: registry, launchTimeOf: launchTimeOf)
        var next = registry
        let ingestion = PresenceReducer.ingest(.probe(update), into: &next)
        var effects: [AgentMonitorEffect] = []
        if ingestion.boundHost != nil,
           let reduction = ZombieTurnReducer.reduce(
               update: update, in: next, launchTimeOf: launchTimeOf) {
            next = reduction.registry
            effects = reduction.effects
        }
        let gated = SessionVisibilityEffectGate.reconcile(
            before: registry,
            after: next,
            isDirectInput: false,
            effects: effects
        )
        return AgentMonitorReduction(registry: next, effects: gated)
    }

    /// A probe that found no holder becomes one that found the process running a turn with an unanswered request, verified by
    /// pid and launch time. Such a session need not be present still (the probe clock may have moved past its windows, as after
    /// sleep), but it must have been in contact and its source must not have ended it since.
    private static func holdingOpenRequest(
        _ update: SessionLivenessEvent,
        in registry: AgentPresenceIndex,
        launchTimeOf: (Int32) -> ProcessLaunchTimeQuery
    ) -> SessionLivenessEvent {
        guard case .absent = update.liveness,
              let record = registry[update.sessionID],
              let facts = record.presenceRow?.facts,
              facts.hasContact, !facts.isSourceEnded else { return update }
        let asking = record.presence.inputTurns.filter { !$0.inputInbox.requests.isEmpty }
        guard let executor = asking.compactMap(\.executor).first(where: {
            ZombieTurnReducer.isRunning($0, launchTimeOf: launchTimeOf) == true
        }) else { return update }
        return SessionLivenessEvent(
            sessionID: update.sessionID,
            liveness: .alive(
                AgentProcessIdentity(pid: executor.pid, launchTime: executor.launchTime, kind: .executor),
                reliability: .bestEffort
            ),
            checkedAt: update.checkedAt
        )
    }
}
