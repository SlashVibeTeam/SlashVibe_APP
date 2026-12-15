import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

@Suite struct CodexWaitingHookTests {
    private let session = SessionID(product: .codex, productSessionID: "waiting-test")
    private let questions = #"[{"title":"选择功能（可多选）","options":["Time","Battery","Network"]}]"#

    enum Outcome: Sendable, CaseIterable {
        case passThrough, submit, disconnected, screenLost
    }

    @Test(.bug(id: "codex-desktop-async-question-without-follower"),
          arguments: Outcome.allCases)
    func theSameRolloutQuestionCanOnlyBeAnsweredThroughALiveWaitingHook(_ outcome: Outcome) async throws {
        let relay = Relay()
        let runtime = AgentWritebackCoordinator(transport: relay, codexIpc: CodexIPCReplyPortSpy())
        let coordinator = AgentMonitorCoordinator(
            drainPort: runtime, completionPort: CompletionJumpPortSpy(),
            writebackPort: runtime, jumpPort: CompletionJumpPortSpy())
        let ingress = AgentMonitorBridgeIngress(
            routeRuntime: runtime,
            lanes: [.codex: HookLaneConfiguration(
                adapter: CodexObservationAdapter.self,
                policy: HookLanePolicy(approvalYield: [.gui: .always]),
                pairingMechanisms: [.toolPermission])],
            waitingScreenForAsyncQuestion: { outcome == .passThrough ? nil : .init(rawValue: 9) })
        await ingress.attach(coordinator)
        await ingress.attach(relay)
        do {
            try await exercise(outcome, relay: relay, coordinator: coordinator, ingress: ingress)
        } catch {
            await ingress.shutdown()
            throw error
        }
        await ingress.shutdown()
    }

    private func exercise(_ outcome: Outcome, relay: Relay, coordinator: AgentMonitorCoordinator,
                          ingress: AgentMonitorBridgeIngress) async throws {
        let date = Date().addingTimeInterval(-2)
        let time = date.addingTimeInterval(1)
        let turn = TurnID(sessionID: session, turnKey: "turn-1")
        await coordinator.ingest([
            AgentObservation(sessionID: session, occurredAt: date, observedAt: date,
                             evidence: .persistedRecord, payload: .session(.started)),
            AgentObservation(sessionID: session, occurredAt: date, observedAt: date,
                             evidence: .persistedRecord, payload: .session(.surface(.gui))),
            AgentObservation(sessionID: session, occurredAt: date, observedAt: date,
                             evidence: .persistedRecord, payload: .turn(
                                 turnKey: turn.turnKey, parentTurnKey: nil, observation: .started(TurnStartObservation()))),
        ])
        await coordinator.ingest([SessionLivenessEvent(
            sessionID: session, liveness: .alive(AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp),
                                               reliability: .authoritative), checkedAt: date)])
        let rollout = CodexRolloutParser.parse(
            line: """
            {"type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-1",
            "item":{"type":"AgentMessage","delivery":"async","id":"call_1","content":[{"type":"Text","text":"选择功能"}],"questions":\(questions)}}}
            """,
            session: CodexRolloutSessionMeta(threadID: session.productSessionID, cwd: "/tmp", transcriptPath: "/tmp/test.jsonl"),
            observedAt: time, currentTurnKey: turn.turnKey)
        await coordinator.ingest(rollout.observations)
        let original = try #require(await coordinator.latestSnapshot()?.presences[session]?.inputInbox.nextQuestion)
        #expect(original.responseCapability == .sourceOnly)

        let payload = """
        {"session_id":"waiting-test","turn_id":"turn-1","transcript_path":"/tmp/test.jsonl",
         "hook_event_name":"PostToolUse","tool_name":"request_user_input_async","tool_use_id":"call_1",
         "tool_response":"{\\"accepted\\":true}","tool_input":{"questions":\(questions)}}
        """
        let connection = HookTransportConnectionID()
        relay.incoming.yield((connection, HookIngestFrame(
            provider: .codex, frameID: "post", payload: Data(payload.utf8),
            context: HookInvocationContext(bundleIdentifier: "com.openai.codex", capturedAt: Date(), cwd: "/tmp",
                                           parentPid: nil, termProgram: nil, termSessionId: nil, tmuxPane: nil, tty: nil),
            deliveryMode: .blocking, observedAt: Date())))

        if outcome == .passThrough {
            try #require(await eventuallyHolds { await relay.closed == [connection] })
            #expect(await relay.replies.isEmpty)
            #expect(await coordinator.latestSnapshot()?.presences[session]?.inputInbox.nextQuestion == original)
            return
        }

        try #require(await eventuallyHolds {
            await coordinator.latestSnapshot()?.presences[session]?.inputInbox.nextQuestion?.responseCapability == .writeBack
        })
        let request = try #require(await coordinator.latestSnapshot()?.presences[session]?.inputInbox.nextQuestion)
        #expect(request.id == original.id)
        #expect(request.prompt == original.prompt)
        let question = try #require(request.prompt.questions.first)
        guard case .multipleChoice(let options) = question.answerMode, options.count >= 3 else {
            Issue.record("Expected selectable suggestions for the multiple-choice question")
            return
        }
        let answer = try QuestionAnswer(question: question, value: .multipleChoice(
            optionIDs: [options[0].id, options[2].id], freeformText: nil))
        let submission = try QuestionSubmission(request: request, answers: [answer])

        await ingress.releaseScreenQuestions(for: .init(rawValue: 8))
        #expect(await relay.closed.isEmpty)
        if outcome == .disconnected || outcome == .screenLost {
            if outcome == .screenLost {
                await ingress.releaseScreenQuestions(for: .init(rawValue: 9))
                #expect(await relay.closed == [connection])
            } else {
                relay.disconnect.yield(connection)
            }
            try #require(await eventuallyHolds {
                await coordinator.latestSnapshot()?.presences[session]?.inputInbox.nextQuestion?.responseCapability == .sourceOnly
            })
            await #expect(throws: UserInputWritebackError.routeUnavailable) { try await coordinator.submit(submission) }
            #expect(await relay.replies.isEmpty)
            return
        }

        try await coordinator.submit(submission)
        #expect(await relay.closed == [connection])
        #expect(await relay.replies == [connection])
        let presence = try #require(await coordinator.latestSnapshot()?.presences[session])
        #expect(presence.inputInbox.nextQuestion == nil)
        let answers = presence.turns[turn]?.activityLog.activities.compactMap { activity -> String? in
            guard case .userInput(let input) = activity, input.id == request.id else { return nil }
            return input.answeredQuestions[question.id]
        }
        #expect(answers == ["Network Time"])
        await #expect(throws: UserInputWritebackError.routeUnavailable) { try await coordinator.submit(submission) }
        #expect(await relay.replies == [connection])
    }

    /// A disconnected relay models a question timeout independently of its write response.
    private actor Relay: HookFrameSource {
        nonisolated let frames: AsyncStream<(HookTransportConnectionID, HookIngestFrame)>
        nonisolated let incoming: AsyncStream<(HookTransportConnectionID, HookIngestFrame)>.Continuation
        nonisolated let connectionLost: AsyncStream<HookTransportConnectionID>
        nonisolated let disconnect: AsyncStream<HookTransportConnectionID>.Continuation
        private(set) var closed: [HookTransportConnectionID] = []
        private(set) var replies: [HookTransportConnectionID] = []

        init() {
            (frames, incoming) = AsyncStream.makeStream(of: (HookTransportConnectionID, HookIngestFrame).self)
            (connectionLost, disconnect) = AsyncStream.makeStream(of: HookTransportConnectionID.self)
        }

        func sendResponse(_ data: Data, on connectionID: HookTransportConnectionID) async -> Bool {
            replies.append(connectionID)
            return true
        }

        func closeConnection(_ connectionID: HookTransportConnectionID) async {
            closed.append(connectionID)
        }
    }
}
