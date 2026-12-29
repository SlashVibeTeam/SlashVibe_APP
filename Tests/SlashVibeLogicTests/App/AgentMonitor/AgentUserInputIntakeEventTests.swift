import Foundation
@testable import SlashVibeApplication
import SlashVibeDomain
import Testing

/// The persisted intake record of a user input request (`AgentUserInputIntakeEvent`): a waiting card that never shows on the
/// device is traced from it, so a dropped request names the reduction's reason, and a kept question names whether the
/// Screen can answer it and, when not, why.
@Suite struct AgentUserInputIntakeEventTests {

    private let sessionID = SessionID(product: .claudeCode, productSessionID: "intake-session")
    private let turnKey = "turn-1"
    private let baseTime = Date(timeIntervalSince1970: 1_783_000_000)

    enum Row: String, CaseIterable, Sendable {
        /// Four multiple-choice questions of four options, with write-back.
        case answerableOnTheScreen
        /// A question with seven options, more than the Screen shows.
        case tooManyOptions
        /// Questions sent and answered one by one: a choice first, then free text.
        case laterFreeTextOfAnAsynchronousRequest
        /// A question only the agent's own window can answer.
        case sourceOnly
        /// A question that arrives after the turn completed.
        case droppedOnACompletedTurn
    }

    @Test(arguments: Row.allCases)
    func intakeRecordNamesWhatBecameOfTheRequest(row: Row) throws {
        var registry = reduce(observation(.turn(turnKey: turnKey, parentTurnKey: nil,
                                                observation: .started(TurnStartObservation(taskPrompt: "ask"))), at: 0),
                              in: AgentPresenceIndex())
        if row == .droppedOnACompletedTurn {
            registry = reduce(observation(.turn(turnKey: turnKey, parentTurnKey: nil,
                                                observation: .completed(TurnCompletionObservation(text: "done"))), at: 5),
                              in: registry)
        }
        let input: AgentObservation = switch row {
        case .answerableOnTheScreen: question(Array(repeating: (4, true), count: 4), capability: .writeBack)
        case .tooManyOptions: question([(2, false), (7, false)], capability: .writeBack)
        case .laterFreeTextOfAnAsynchronousRequest:
            question([(2, false), (0, false)], capability: .writeBack, anchor: .assistantMessage(key: "toolu_ask"))
        case .sourceOnly: question([(2, false)], capability: .sourceOnly)
        case .droppedOnACompletedTurn: question([(2, false)], capability: .writeBack)
        }
        let reduction = AgentObservationReducer.reduce(input, in: registry)
        let event = try #require(AgentUserInputIntakeEvent(
            observation: input, disposition: reduction.disposition, registry: reduction.registry))

        #expect(event.source == .direct)
        #expect(event.requestKey == "toolu_ask")
        switch row {
        case .answerableOnTheScreen:
            #expect(event.question?.shape == ["multi4", "multi4", "multi4", "multi4"])
            #expect(event.question?.screenHandoffReason == nil)
        case .tooManyOptions:
            #expect(event.question?.screenHandoffReason == "question1=options7")
        case .laterFreeTextOfAnAsynchronousRequest:
            #expect(event.question?.shape == ["single2", "free"])
            #expect(event.question?.screenHandoffReason == nil)
        case .sourceOnly:
            #expect(event.question?.screenHandoffReason == "capability=sourceOnly")
        case .droppedOnACompletedTurn:
            #expect(event.disposition == .ignored(.turnAlreadyTerminal))
            #expect(event.question == nil)
        }
    }

    private func reduce(_ observation: AgentObservation, in registry: AgentPresenceIndex) -> AgentPresenceIndex {
        AgentObservationReducer.reduce(observation, in: registry).registry
    }

    /// A question without options asks for free text.
    private func question(
        _ questions: [(options: Int, multiple: Bool)],
        capability: UserInputResponseCapability,
        anchor: QuestionAnchor = .toolActivity(key: "toolu_ask")
    ) -> AgentObservation {
        let items = questions.enumerated().map { index, question in
            let options = (0..<question.options).map {
                QuestionOptionObservation(optionKey: "q\(index)-o\($0)", label: "Option \($0)")
            }
            return QuestionItemObservation(
                questionKey: "q\(index)", text: "Question \(index)?",
                answerMode: options.isEmpty
                    ? .freeText : question.multiple ? .multipleChoice(options: options) : .singleChoice(options: options))
        }
        let request = UserInputRequestObservation.question(QuestionRequestObservation(
            anchor: anchor,
            responseCapability: capability,
            prompt: QuestionPromptObservation(questions: items)))
        return observation(.activity(turnKey: turnKey, observation: .userInput(UserInputActivityObservation(
            requestKey: "toolu_ask", kind: .question, update: .requested(request)))), at: 10)
    }

    private func observation(_ payload: AgentObservationPayload, at offset: TimeInterval) -> AgentObservation {
        AgentObservation(
            sessionID: sessionID,
            occurredAt: baseTime.addingTimeInterval(offset),
            observedAt: baseTime.addingTimeInterval(offset),
            evidence: .directEvent,
            payload: payload)
    }
}
