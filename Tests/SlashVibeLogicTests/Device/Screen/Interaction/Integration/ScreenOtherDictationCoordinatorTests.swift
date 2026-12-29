import Foundation
import os
import SlashVibeDeviceProtocols
import SlashVibeDomain
import Testing
@testable import SlashVibeApplication

@MainActor
@Suite
struct ScreenOtherDictationCoordinatorTests {
    @Test(.bug(id: "screen-other-reused-round-after-reconnect"))
    func aReusedCandidateOnlyReceivesSpeechFromItsOwnConnection() async throws {
        let voice = Voice()
        let device = Device()
        let workflow = ScreenQuestionWorkflow()
        let coordinator = ScreenOtherDictationCoordinator(
            transport: device, questionWorkflow: workflow, logHandler: { _, _ in })
        let snapshot = question()
        let board = AgentTaskBoardProjection().makeTaskBoard(from: snapshot)
        let interaction = try #require(board.cards.first?.interaction)
        let other = try #require(interaction.options.first(where: { $0.kind == .other }))
        let candidate = USBInputReport.OtherCandidate(
            waitingID: interaction.waitingID, optionID: other.id, round: 1)
        workflow.bindings.record(board, sequence: 1)
        let old = EndpointBindingGeneration(rawValue: 1)
        let new = EndpointBindingGeneration(rawValue: 2)
        var received = 0
        func start(_ generation: EndpointBindingGeneration) -> UUID? {
            coordinator.begin(candidate, generation: generation, current: { _ in snapshot }) { id in
                let completion: @MainActor @Sendable (VoiceSessionCompletion) -> Void = { value in
                    coordinator.complete(id, completion: value) { _ in snapshot }
                    received += 1
                }
                return try voice.beginScreenOtherDictation { value in
                    Task { await completion(value) }
                }
            }
        }
        try #require(start(old) != nil)
        try #require(await eventuallyHolds { await device.results(for: old).count == 1 })
        coordinator.reset()
        workflow.reset()
        workflow.bindings.record(board, sequence: 1)
        try #require(start(new) != nil)
        try #require(await eventuallyHolds { await device.results(for: new).count == 1 })
        try #require(voice.completionCount == 2)
        voice.finish(0, text: "Old answer")
        try #require(await eventuallyHolds { @MainActor in received == 1 })
        voice.finish(1, text: "New answer")
        try #require(await eventuallyHolds { await device.results(for: new).count == 2 })
        let results = await device.results(for: new)
        #expect(results.map(\.status) == [.captureStarted, .finalText])
        #expect(results.last?.text == "New answer")
    }

    @Test(arguments: [ScreenOtherStart.started(UUID()), .stoppedPrevious])
    func synchronousCompletionWaitsForAcceptance(_ decision: ScreenOtherStart) async throws {
        let device = Device()
        let workflow = ScreenQuestionWorkflow()
        let coordinator = ScreenOtherDictationCoordinator(
            transport: device, questionWorkflow: workflow, logHandler: { _, _ in })
        let snapshot = question()
        let board = AgentTaskBoardProjection().makeTaskBoard(from: snapshot)
        let interaction = try #require(board.cards.first?.interaction)
        let other = try #require(interaction.options.first(where: { $0.kind == .other }))
        let candidate = USBInputReport.OtherCandidate(
            waitingID: interaction.waitingID, optionID: other.id, round: 1)
        workflow.bindings.record(board, sequence: 1)
        let generation = EndpointBindingGeneration(rawValue: 3)
        let completion = VoiceSessionCompletion(
            kind: .deliveredToScreen(result: .init(original: "Answer", polished: "Answer")),
            startedAt: Date(), sessionDuration: 1, audio: nil)
        let capture = coordinator.begin(candidate, generation: generation, current: { _ in snapshot }) { id in
            coordinator.complete(id, completion: completion) { _ in snapshot }
            return decision
        }
        if case .started(let id) = decision {
            #expect(capture == id)
            try #require(await eventuallyHolds { await device.results(for: generation).count == 2 })
            let results = await device.results(for: generation)
            #expect(results.map(\.status) == [.captureStarted, .finalText])
            #expect(results.last?.text == "Answer")
        } else {
            #expect(capture == nil)
            #expect(workflow.questionProgressByCardID.values.allSatisfy { $0.otherDictation.isEmpty })
            #expect(await device.results(for: generation).isEmpty)
        }
    }

    private func question() -> AgentMonitorSnapshot {
        let now = Date(timeIntervalSince1970: 1_785_000_000)
        let session = SessionID(product: .codex, productSessionID: "other-round")
        let turn = TurnID(sessionID: session, turnKey: "turn")
        let request = UserInputID(turnID: turn, kind: .question, requestKey: "request")
        let id = QuestionID(requestID: request, questionKey: "choice")
        let option = QuestionOption(
            id: QuestionOptionID(questionID: id, optionKey: "other"), label: "Other", allowsFreeform: true)
        let item = QuestionItem(id: id, text: "Choose", answerMode: .singleChoice(options: [option]))
        let question = QuestionRequest(
            id: request, requestedAt: now, anchor: .toolActivity(key: request.requestKey),
            responseCapability: .writeBack, prompt: QuestionPrompt(questions: [item]))
        let presence = AgentPresence(
            session: SessionDescriptor(id: session, title: "Question"),
            turns: [turn: Turn(id: turn, startedAt: now, activityLog: TurnActivityLog(
                turnID: turn, activities: [.userInput(.init(request: .question(question)))]),
                state: .working(lastActivityAt: now))])
        return AgentMonitorSnapshot(presences: [session: presence])
    }

    private final class Voice: ScreenOtherDictationPort {
        private let completions = OSAllocatedUnfairLock(initialState: [@Sendable (VoiceSessionCompletion) -> Void]())

        var completionCount: Int { completions.withLock { $0.count } }

        func beginScreenOtherDictation(
            completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
        ) throws(VoiceCaptureStartError) -> ScreenOtherStart {
            completions.withLock { $0.append(completion) }
            return .started(UUID())
        }

        func finish(_ index: Int, text: String) {
            let callback = completions.withLock { $0[index] }
            callback(VoiceSessionCompletion(
                kind: .deliveredToScreen(result: VoiceTranscriptResult(original: text, polished: text)),
                startedAt: Date(), sessionDuration: 1, audio: nil))
        }
    }

    private actor Device: ScreenOtherDictationResultPort {
        private var received: [(EndpointBindingGeneration, USBOtherDictationResult)] = []

        func sendOtherDictationResult(
            _ result: USBOtherDictationResult, expectedGeneration: EndpointBindingGeneration
        ) async throws {
            received.append((expectedGeneration, result))
        }

        func results(for generation: EndpointBindingGeneration) -> [USBOtherDictationResult] {
            received.filter { $0.0 == generation }.map { $0.1 }
        }
    }
}
