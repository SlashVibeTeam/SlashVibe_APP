import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeApp

@Suite @MainActor
struct IslandQuestionDraftTests {
    @Test(.bug(id: "waiting-async-completion-preempted"))
    func blockingRequestReplacesAnOpenAsyncCompletionEvenWhileBothArePending() throws {
        let session = SessionID(product: .codex, productSessionID: "completion")
        let turn = TurnID(sessionID: session, turnKey: "turn")
        func request(_ key: String, anchor: QuestionAnchor) -> QuestionRequest {
            let id = UserInputID(turnID: turn, kind: .question, requestKey: key)
            let questionID = QuestionID(requestID: id, questionKey: key)
            let option = QuestionOption(id: .init(questionID: questionID, optionKey: "yes"), label: "Yes")
            let question = QuestionItem(id: questionID, text: key, answerMode: .singleChoice(options: [option]))
            return QuestionRequest(id: id, requestedAt: Date(), anchor: anchor, responseCapability: .writeBack,
                                   prompt: QuestionPrompt(questions: [question]))
        }
        let earlier = request("async", anchor: .assistantMessage(key: "async"))
        let blocking = request("sync", anchor: .toolActivity(key: "sync"))
        let original = UserInputInbox(requests: [.question(earlier)])
        let both = UserInputInbox(requests: [.question(earlier), .question(blocking)])
        let editor = try #require(AgentIslandModel.completionBody(for: earlier, in: original))
        #expect(AgentIslandModel.completionBody(for: editor.request, in: both) == nil)
        #expect(AgentIslandModel.completionBody(for: blocking, in: both)?.request == blocking)
    }

    @Test
    func completionPrefillsConfirmedMultiChoiceAndOtherWithoutInventingSkippedAnswers() throws {
        let session = SessionID(product: .codex, productSessionID: "screen")
        let id = UserInputID(turnID: TurnID(sessionID: session, turnKey: "t"), kind: .question, requestKey: "q")
        let questions = (0..<3).map { i in
            let questionID = QuestionID(requestID: id, questionKey: "\(i)")
            let choices = ["A", "Other"].map { label in
                QuestionOption(id: .init(questionID: questionID, optionKey: label),
                               label: label, allowsFreeform: label == "Other")
            }
            return QuestionItem(id: questionID, text: "Q\(i)", answerMode: .multipleChoice(options: choices))
        }
        let request = QuestionRequest(id: id, requestedAt: Date(), anchor: .toolActivity(key: id.requestKey),
                                      responseCapability: .writeBack, prompt: QuestionPrompt(questions: questions))
        let confirmed = try [questions[0], questions[2]].map { question in
            try QuestionAnswer(question: question, value: .multipleChoice(
                optionIDs: [.init(questionID: question.id, optionKey: "A"),
                            .init(questionID: question.id, optionKey: "Other")], freeformText: "Offline"))
        }
        var draft = IslandQuestionDraft(confirmed: confirmed)
        #expect(draft.answers(for: request) == nil)
        #expect(questions.first { draft.answer(for: $0) == nil }?.id == questions[1].id)
        let missing = questions[1].id
        draft.multi[missing] = [.init(questionID: missing, optionKey: "Other")]
        #expect(draft.answers(for: request) == nil)
        draft.freeText[missing] = "Second"
        let merged = try #require(draft.answers(for: request))
        #expect(merged.map(\.questionID) == questions.map(\.id))
        #expect(merged[0] == confirmed[0] && merged[2] == confirmed[1])
        #expect(draft.answers(for: request, excluding: [questions[0].id]) == nil)
    }
}
