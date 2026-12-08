import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// Grok Build's hook frames as cards see them (design/agents/grok-build.md "Live events").
/// Fixture: `Tests/Fixtures/AgentMonitor/grok-build/hook-turn.*` (synthetic; the shapes are in the README there).
@Suite struct GrokBuildObservationAdapterTests {

    private static let sessionID = SessionID(product: .grokBuild, productSessionID: "0199f0a1-7c2e-7000-8000-00000000a001")

    private static func frames() throws -> [(payload: Data, context: HookInvocationContext)] {
        let dir = AgentMonitoringFixturePaths.grokBuildFixturesDir()
        let payloads = try String(contentsOf: dir.appendingPathComponent("hook-turn.payloads.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { Data($0.utf8) }
        let contextLine = try String(contentsOf: dir.appendingPathComponent("hook-turn.contexts.jsonl"), encoding: .utf8)
            .split(separator: "\n")[0]
        let context = try JSONDecoder().decode(HookInvocationContext.self, from: Data(contextLine.utf8))
        return payloads.map { ($0, context) }
    }

    private static func observe(_ index: Int) throws -> [AgentObservationPayload] {
        let frame = try frames()[index]
        let result = GrokBuildObservationAdapter.observations(
            frameID: "f\(index)", payload: frame.payload, context: frame.context,
            deliveryMode: .fireAndForget, observedAt: frame.context.capturedAt
        )
        let observations = try result.get()
        #expect(observations.allSatisfy { $0.sessionID == sessionID && $0.evidence == .directEvent })
        return observations.map(\.payload)
    }

    private static let policy = AgentObservationPayload.session(.approvalPolicy(
        .askAlways, raw: RawApprovalPolicy(approvalPolicy: "default"), reviewer: .unknown))

    @Test
    func sessionStartShowsATerminalCardWithItsDirectoryAndJump() throws {
        #expect(try Self.observe(0) == [
            .session(.started),
            .session(.surface(.cli)),
            .session(.descriptor(SessionDescriptorObservation(workingDirectory: "/tmp/grok-demo"))),
            .session(.jumpAnchor(.terminal(.appleTerminalTab(tty: "/dev/ttys009")))),
            Self.policy,
        ])
    }

    @Test
    func aTurnRunsFromPromptToStopUnderItsPromptId() throws {
        #expect(try Self.observe(1).prefix(1) == [
            .turn(turnKey: "p1", parentTurnKey: nil,
                  observation: .started(TurnStartObservation(taskPrompt: "The login test is failing, fix it"))),
        ])
        #expect(try Self.observe(2) == [
            .activity(turnKey: "p1", observation: .tool(ToolActivityObservation(
                activityKey: "t1", update: .started(operation: .shell(command: "npm test"))))),
            Self.policy,
        ])
        #expect(try Self.observe(3).first == .activity(turnKey: "p1", observation: .tool(
            ToolActivityObservation(activityKey: "t1", update: .ended))))
        #expect(try Self.observe(4).first == .activity(turnKey: "p1", observation: .tool(
            ToolActivityObservation(activityKey: "t2", update: .started(
                operation: .tool(name: "search_replace", inputSummary: "src/login.ts"))))))
        #expect(try Self.observe(5).first == .activity(turnKey: "p1", observation: .tool(
            ToolActivityObservation(activityKey: "t2", update: .failed(text: "file changed on disk")))))
        #expect(try Self.observe(6).first == .turn(turnKey: "p1", parentTurnKey: nil,
            observation: .completed(TurnCompletionObservation(text: "All tests pass"))))
    }

    /// Grok Build 1.0.44 user guide `10-hooks.md`, "Stop Decision Control": an interrupt sends StopCancelled and an API error
    /// StopFailure. A frame that carries only `hookEventName` (a snake_case value) is accepted too.
    @Test
    func interruptedTurnShowsAbortedAndAnApiErrorShowsFailed() throws {
        #expect(try Self.observe(8).first == .turn(turnKey: "p2", parentTurnKey: nil,
            observation: .aborted(TurnCompletionObservation())))
        #expect(try Self.observe(9).first == .turn(turnKey: "p3", parentTurnKey: nil,
            observation: .failed(TurnCompletionObservation(text: "429 Too Many Requests"))))
    }

    /// A subagent's frames and the extra Stop a closing session sends show nothing; SessionEnd ends the card.
    @Test
    func subagentFramesAndTheClosingStopLeaveTheCardAlone() throws {
        #expect(try Self.observe(7).isEmpty)
        #expect(try Self.observe(10).isEmpty)
        #expect(try Self.observe(11) == [.session(.ended), Self.policy])
    }

    @Test(arguments: [
        ("session_start", "SessionStart"), ("post_tool_use_failure", "PostToolUseFailure"),
        ("stopCancelled", "StopCancelled"), ("Stop", "Stop"),
    ])
    func everySpellingOfAnEventNameReachesTheSameEvent(raw: String, expected: String) {
        #expect(GrokBuildObservationAdapter.eventName(.object(["hookEventName": .string(raw)])) == expected)
    }
}
