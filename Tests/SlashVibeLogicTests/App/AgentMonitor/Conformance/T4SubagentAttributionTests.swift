import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

/// Subagent attribution — a late stop across turns is attributed by `agent_id` (design/reduction.md "Activity").
///
/// Invariants:
/// 1. A subagent turn uses `agent_id` as its turnKey, with parent pointing to the main turn that spawned it; the
///    turn/prompt id carried by a subagent frame is not the parent turn's key;
/// 2. A main turn change does not reclaim subagent turns (a new main turn only replaces the old main turn);
/// 3. A late SubagentStop (whose frame context already belongs to a newer turn) hits the subagent turn by `agent_id` and
///    ends it, **without** affecting the current main turn;
/// 4. A finished subagent's next prompt, which Codex reports as a turn start without a parent, leaves the main turn.
///
/// fixture: `fixtures/conformance/<provider>/t4-subagent-late-stop.*`, all real captured frames.
/// The Claude side has the natural cross-turn shape (SubagentStart is in turn cd3b3114, and the stop appears in the context of turn
/// 53fccf0e two turns later); on the Codex side, spawn_agent PostToolUse creates the turn + SubagentStart fills in the role.
@Suite struct T4SubagentAttributionTests {

    private static let scenario = "t4-subagent-late-stop"

    @Test(arguments: ConformanceHarness.hookScenarioAgents)
    func lateSubagentStopAttributesByAgentIDNotFrameContext(product: AgentProduct) throws {
        let (steps, rejections) = try replayed(product: product)
        #expect(rejections.isEmpty)
        #expect(steps.count >= 5)

        // Subagent turn established: parent points to the main turn at the time, and it is not ended
        let firstMain = try #require(
            steps[0].registry.presentPresences.values.first?.currentMainTurn?.id
        )
        let afterStartStep = try #require(steps.first { !ConformanceHarness.subagentTurns(in: $0.registry).isEmpty })
        let sub = try #require(ConformanceHarness.subagentTurns(in: afterStartStep.registry).first)
        #expect(sub.parentTurnID == firstMain)
        #expect(sub.state.isTerminal == false)

        // After the main turn changes and before the late stop arrives: the subagent turn is alive (the new main turn does not reclaim subagent turns)
        let beforeStop = steps[steps.count - 2]
        let surviving = try #require(ConformanceHarness.subagentTurns(in: beforeStop.registry).first { $0.id == sub.id })
        #expect(surviving.state.isTerminal == false)
        let midMain = try #require(beforeStop.registry.presentPresences.values.first?.currentMainTurn)
        #expect(midMain.id != firstMain)

        // Late stop: ends the subagent turn by agent_id; the current main turn is unaffected
        let final = steps[steps.count - 1].registry
        let finalSub = try #require(ConformanceHarness.subagentTurns(in: final).first { $0.id == sub.id })
        guard case .completed = finalSub.state else {
            Issue.record("expected subagent turn completed, got \(finalSub.state)")
            return
        }
        let finalMain = try #require(final.presentPresences.values.first?.currentMainTurn)
        #expect(finalMain.id != sub.id)
        guard case .working = finalMain.state else {
            Issue.record("expected main turn still working, got \(finalMain.state)")
            return
        }
    }

    @Test
    func aFinishedCodexSubagentsNextPromptLeavesTheMainTurnOnTheCard() throws {
        let recorded = try ConformanceHarness.frames(for: .codex, scenario: Self.scenario)
        // The main prompt, the spawn and SubagentStart, then SubagentStop.
        let stop = recorded[5]
        let promptedAt = stop.observedAt.addingTimeInterval(1)
        let payload = """
        {"session_id":"019fb7ba-cb18-7a21-9581-be2727c87793","turn_id":"019fb7bb-6211-7440-b675-f1d8dd0addf3",\
        "agent_id":"019fb7bb-61d3-73b3-b170-187aa6a59a4b","agent_type":"default",\
        "transcript_path":"/Users/example/.codex/sessions/rollout-subagent.jsonl",\
        "hook_event_name":"UserPromptSubmit","prompt":"List the headings too."}
        """
        let nextPrompt = ConformanceHarness.Frame(
            frameID: "subagent-next-prompt",
            payload: Data(payload.utf8),
            context: HookInvocationContext(
                bundleIdentifier: stop.context.bundleIdentifier, capturedAt: promptedAt, cwd: stop.context.cwd,
                parentPid: stop.context.parentPid, termProgram: stop.context.termProgram,
                termSessionId: nil, tmuxPane: nil, tty: nil),
            deliveryMode: .fireAndForget,
            observedAt: promptedAt)

        let result = ConformanceHarness.replayThroughReducer(
            frames: Array(recorded[0...3]) + [stop, nextPrompt], adapter: CodexObservationAdapter.self)

        #expect(result.rejections.isEmpty)
        let before = try #require(result.steps.dropLast().last?.registry.presentPresences.values.first)
        let after = try #require(result.steps.last?.registry.presentPresences.values.first)
        #expect(before.status == .working)
        #expect(after.status == .working)
        #expect(after.currentMainTurn?.id == before.currentMainTurn?.id)
    }

    // MARK: - Helpers

    private func replayed(
        product: AgentProduct
    ) throws -> ([ConformanceHarness.ReducerStep], [HookAdapterRejection]) {
        let binding = try #require(ConformanceHarness.binding(product))
        let frames = try ConformanceHarness.frames(for: product, scenario: Self.scenario)
        let result = ConformanceHarness.replayThroughReducer(frames: frames, adapter: binding.adapter)
        return (result.steps, result.rejections)
    }
}
