import Foundation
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
            voicePort: voice, transport: device, questionWorkflow: workflow,
            hostSessionHandoff: HostSessionHandoffCoordinator(
                externalAppFocus: nil, jumpPort: nil, log: { _, _ in }),
            logHandler: { _, _ in })
        let snapshot = question()
        let board = AgentTaskBoardProjection().makeTaskBoard(from: snapshot)
        let interaction = try #require(board.cards.first?.interaction)
        let other = try #require(interaction.options.first(where: { $0.kind == .other }))
        let candidate = USBInputReport.OtherCandidate(
            waitingID: interaction.waitingID, optionID: other.id, round: 1)
        workflow.applied(board, snapshotNumber: 1)
        let old = EndpointBindingGeneration(rawValue: 1)
        let new = EndpointBindingGeneration(rawValue: 2)
        try #require(coordinator.begin(candidate, generation: old) { snapshot })
        try #require(await eventuallyHolds { await device.results(for: old).count == 1 })
        coordinator.reset()
        workflow.reset()
        workflow.applied(board, snapshotNumber: 1)
        try #require(coordinator.begin(candidate, generation: new) { snapshot })
        try #require(await eventuallyHolds { await device.results(for: new).count == 1 })
        try #require(voice.completions.count == 2)
        voice.finish(0, text: "Old answer")
        voice.finish(1, text: "New answer")
        try #require(await eventuallyHolds { await device.results(for: new).count == 2 })
        let results = await device.results(for: new)
        #expect(results.map(\.status) == [.captureStarted, .finalText])
        #expect(results.last?.text == "New answer")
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

    @MainActor
    private final class Voice: ScreenOtherDictationPort {
        var completions: [@MainActor (VoiceSessionCompletion) -> Void] = []

        func beginScreenOtherDictation(
            completion: @escaping @MainActor (VoiceSessionCompletion) -> Void
        ) throws(VoiceCaptureStartError) -> ScreenOtherStart {
            completions.append(completion)
            return .started
        }

        func finish(_ index: Int, text: String) {
            completions[index](VoiceSessionCompletion(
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
