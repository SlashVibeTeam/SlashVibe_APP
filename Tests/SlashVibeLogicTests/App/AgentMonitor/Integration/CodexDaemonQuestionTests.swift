import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeApplication
import SlashVibeInfrastructure
import Testing

@Suite struct CodexDaemonQuestionTests {

    private let sessionID = SessionID(product: .codex, productSessionID: "conv-1")
    private let baseTime = Date().addingTimeInterval(-5)

    @Test func anAsyncAnswerReachesTheSharedTerminalInItsOriginalTurn() async throws {
        let daemon = CodexDaemonReplyPortSpy()
        let (coordinator, ingress) = await makeHarness(daemon: daemon)
        await observeQuestion(in: coordinator)
        let upgraded = try await pollSnapshot(of: coordinator) { snapshot in
            self.pendingQuestion(in: snapshot)?.responseCapability == .writeBack
        }

        let request = try #require(pendingQuestion(in: upgraded))
        let question = try #require(request.prompt.questions.first)
        guard case .singleChoice(let options) = question.answerMode,
              let firstOption = options.first
        else {
            struct UnexpectedAnswerMode: Error {}
            throw UnexpectedAnswerMode()
        }
        let answer = try QuestionAnswer(
            question: question, value: .singleChoice(optionID: firstOption.id, freeformText: nil)
        )
        try await coordinator.submit(QuestionSubmission(request: request, answers: [answer]))

        let steered = await daemon.steered
        #expect(steered.map(\.threadID) == ["conv-1"])
        #expect(steered.first?.messageText.contains("SwiftPM") == true)
        #expect(steered.first?.turnID == "turn-1")
        let resolved = try await pollSnapshot(of: coordinator) { snapshot in
            self.resolvedUserInput(in: snapshot) != nil
        }
        #expect(pendingUserInput(in: resolved) == nil)
        await ingress.shutdown()
    }

    @Test(arguments: [SessionSurface.gui, .cli, .unknown])
    func losingSharedTerminalOwnershipRevokesTheAnswer(surface: SessionSurface) async throws {
        let daemon = CodexDaemonReplyPortSpy()
        let (coordinator, ingress) = await makeHarness(daemon: daemon)
        await observeQuestion(in: coordinator)
        _ = try await pollSnapshot(of: coordinator) { self.pendingQuestion(in: $0)?.responseCapability == .writeBack }
        await coordinator.ingest([self.surface(surface, offset: 2)])
        _ = try await pollSnapshot(of: coordinator) { self.pendingQuestion(in: $0)?.responseCapability == .sourceOnly }
        #expect(await daemon.steered.isEmpty)
        await ingress.shutdown()
    }

    @Test func synchronousQuestionsStayReadOnlyOnSharedTerminals() async throws {
        let (coordinator, ingress) = await makeHarness(daemon: CodexDaemonReplyPortSpy())
        await observeQuestion(in: coordinator, anchor: .toolActivity(key: "call_00_question"))
        let snapshot = try #require(await coordinator.latestSnapshot())
        #expect(pendingQuestion(in: snapshot)?.responseCapability == .sourceOnly)
        await ingress.shutdown()
    }

    private func observeQuestion(
        in coordinator: AgentMonitorCoordinator, anchor: QuestionAnchor = .assistantMessage(key: "call_00_question")
    ) async {
        await coordinator.ingest(rolloutBatch(questionAnchor: anchor) + [surface(.daemonCLI)])
        await coordinator.ingest(SessionLivenessBatch(
            facts: [SessionLivenessEvidence(
                sessionID: sessionID,
                liveness: .alive(AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .cliWindow),
                                 reliability: .authoritative))],
            checkedAt: baseTime.addingTimeInterval(1), activation: AgentMonitoringActivation()))
    }

    private func surface(_ value: SessionSurface, offset: TimeInterval = 1) -> AgentObservation {
        let now = baseTime.addingTimeInterval(offset)
        return AgentObservation(sessionID: sessionID, occurredAt: now, observedAt: now,
                                evidence: .persistedRecord, payload: .session(.surface(value)))
    }

    private func makeHarness(daemon: CodexDaemonReplyPortSpy) async -> (AgentMonitorCoordinator, CodexDaemonIngress) {
        let runtime = AgentWritebackCoordinator(transport: HookTransportSpy(), daemon: daemon)
        let coordinator = AgentMonitorCoordinator(drainPort: runtime, completionPort: CompletionJumpPortSpy(),
                                                  writebackPort: runtime, jumpPort: CompletionJumpPortSpy())
        let ingress = CodexDaemonIngress(port: NativeApprovalPortSpy(), routeRuntime: runtime)
        await ingress.attach(coordinator)
        await ingress.activate()
        return (coordinator, ingress)
    }

    private func rolloutBatch(
        questionAnchor: QuestionAnchor
    ) -> [AgentObservation] {
        let questionPrompt = QuestionPromptObservation(
            questions: [
                QuestionItemObservation(
                    questionKey: CodexAsyncQuestionParser.questionKey(messageItemID: "call_00_question", index: 0),
                    header: nil,
                    text: "Which build system?",
                    answerMode: .singleChoice(options: [
                        QuestionOptionObservation(
                            optionKey: "SwiftPM",
                            label: "SwiftPM (Recommended)",
                            description: nil,
                            allowsFreeform: false
                        ),
                        QuestionOptionObservation(
                            optionKey: "Xcode",
                            label: "Xcode project",
                            description: nil,
                            allowsFreeform: false
                        ),
                    ])
                )
            ]
        )
        return [
            AgentObservation(
                sessionID: sessionID, occurredAt: baseTime, observedAt: baseTime,
                evidence: .persistedRecord, payload: .session(.started)
            ),
            AgentObservation(
                sessionID: sessionID, occurredAt: baseTime, observedAt: baseTime,
                evidence: .persistedRecord,
                payload: .session(.descriptor(SessionDescriptorObservation(
                    title: "rollout session", workingDirectory: "/tmp"
                )))
            ),
            AgentObservation(
                sessionID: sessionID, occurredAt: baseTime, observedAt: baseTime,
                evidence: .persistedRecord,
                payload: .turn(
                    turnKey: "turn-1", parentTurnKey: nil,
                    observation: .started(TurnStartObservation())
                )
            ),
            AgentObservation(
                sessionID: sessionID, occurredAt: baseTime, observedAt: baseTime,
                evidence: .persistedRecord,
                payload: .activity(
                    turnKey: "turn-1",
                    observation: .userInput(UserInputActivityObservation(
                        requestKey: "call_00_question",
                        kind: .question,
                        update: .requested(.question(QuestionRequestObservation(
                            anchor: questionAnchor,
                            responseCapability: .sourceOnly,
                            prompt: questionPrompt
                        )))
                    ))
                )
            ),
        ]
    }

    // MARK: - Snapshot walking

    private func pendingQuestion(
        in snapshot: AgentMonitorSnapshot
    ) -> QuestionRequest? {
        if case .question(let request)? = pendingUserInput(in: snapshot)?.request {
            return request
        }
        return nil
    }

    private func pendingUserInput(
        in snapshot: AgentMonitorSnapshot
    ) -> UserInputActivity? {
        guard let presence = snapshot.presences[sessionID] else { return nil }
        for (_, turn) in presence.turns {
            for activity in turn.activityLog.activities {
                guard case .userInput(let input) = activity, input.isPending else { continue }
                return input
            }
        }
        return nil
    }

    /// Counterpart of `pendingUserInput`: find user inputs that are resolved (resolution != nil),
    /// used to observe the resolve after a successful submission.
    private func resolvedUserInput(
        in snapshot: AgentMonitorSnapshot
    ) -> UserInputActivity? {
        guard let presence = snapshot.presences[sessionID] else { return nil }
        for (_, turn) in presence.turns {
            for activity in turn.activityLog.activities {
                guard case .userInput(let input) = activity, input.resolution != nil else { continue }
                return input
            }
        }
        return nil
    }

    private func pollSnapshot(
        of coordinator: AgentMonitorCoordinator,
        until predicate: @escaping @Sendable (AgentMonitorSnapshot) -> Bool
    ) async throws -> AgentMonitorSnapshot {
        try #require(await eventuallyHolds {
            await coordinator.latestSnapshot().map(predicate) ?? false
        })
        return try #require(await coordinator.latestSnapshot())
    }
}
