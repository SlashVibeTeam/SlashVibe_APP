import Foundation
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

/// Regression tests for `CodexRolloutParser` parsing of async questions (`request_user_input_async`).
///
/// The fixtures come from a real-device sampling (thread 01a0c39e…, GPT-6-Astra):
/// - Question: the `AgentMessage` of `item_completed` carries `delivery=async` + `questions`;
/// - Answer: the `UserMessage` text of `item_completed` is a marker envelope — it **must not** again trigger a turn start as a
///   user prompt (the old path treated the envelope as a prompt).
/// - Ordinary messages (no questions) behave unchanged.
@Suite struct CodexRolloutAsyncQuestionParsingTests {

    private let session = CodexRolloutSessionMeta(
        threadID: "codex-async-thread", cwd: "/tmp", transcriptPath: "/tmp/t.jsonl")
    private let observedAt = Date(timeIntervalSince1970: 1_783_000_000)
    private let turnKey = "codex-async-turn"

    private func parse(_ line: String) -> [AgentObservation] {
        CodexRolloutParser.parse(
            line: line, session: session, observedAt: observedAt,
            currentTurnKey: turnKey
        ).observations
    }

    private func eventLine(item: String) -> String {
        """
        {"type":"event_msg","timestamp":"2026-09-21T11:02:27.287Z","payload":{"type":"item_completed","item":\(item)}}
        """
    }

    @Test
    func asyncAgentMessageEmitsMessageAnchoredQuestionRequest() {
        // Real-device sample (rollout ordinal 97, question text and entry id verbatim).
        let line = eventLine(item: """
        {"type":"AgentMessage","id":"call_r8o4GrRmWgV1yKBdiPGal8jE","content":[{"type":"Text","text":"Does the async question UI you see match expectations?\\n- Matches expectations\\n- There is a problem, I will add details"}],"phase":"final_answer","delivery":"async","questions":[{"title":"Does the async question UI you see match expectations?","options":["Matches expectations","There is a problem, I will add details"]}]}
        """)

        let observations = parse(line)

        #expect(observations.count == 1)
        guard case .activity(let parsedTurnKey, .userInput(let ui))? = observations.first?.payload else {
            Issue.record("expected userInput observation, got \(observations)")
            return
        }
        #expect(parsedTurnKey == turnKey)
        #expect(ui.requestKey == "call_r8o4GrRmWgV1yKBdiPGal8jE")
        guard case .requested(.question(let request)) = ui.update else {
            Issue.record("expected requested question")
            return
        }
        guard case .assistantMessage(let key) = request.anchor else {
            Issue.record("expected assistantMessage anchor")
            return
        }
        #expect(key == "call_r8o4GrRmWgV1yKBdiPGal8jE")
        #expect(request.responseCapability == .sourceOnly)

        let questions = request.prompt.questions
        #expect(questions.count == 1)
        #expect(questions[0].text == "Does the async question UI you see match expectations?")
        #expect(
            questions[0].questionKey
                == "[\"request_user_input_async\",\"call_r8o4GrRmWgV1yKBdiPGal8jE\",0]"
        )
        guard case .singleChoice(let options) = questions[0].answerMode else {
            Issue.record("expected singleChoice")
            return
        }
        // Two native options + one freeform fallback (tool contract: free text is always allowed).
        #expect(options.count == 3)
        #expect(options[0].label == "Matches expectations")
        #expect(options[0...1].allSatisfy { !$0.allowsFreeform })
        #expect(options[2].allowsFreeform)
    }

    @Test(arguments: ["请选择（可多选）", "哪些项目？可多选，填写编号", "Features (select all that apply)"])
    func explicitMultipleSelectionPreservesTheSuggestionKeysAndOther(_ title: String) throws {
        let mode = try modeForPrompt(title, options: ["Time", "Battery"])
        guard case .multipleChoice(let options) = mode else {
            Issue.record("Expected a multiple-choice question")
            return
        }
        #expect(options.map(\.optionKey) == ["Time", "Battery", CodexAsyncQuestionParser.freeformOptionKey])
        #expect(options.map(\.allowsFreeform) == [false, false, true])
    }

    @Test(arguments: ["不可多选", "选择一个选项", "How does multi-select work?"])
    func aQuestionWithoutAnExplicitMultipleSelectionInstructionStaysSingle(_ title: String) throws {
        guard case .singleChoice = try modeForPrompt(title, options: ["A", "B"]) else {
            Issue.record("Expected a single-choice question")
            return
        }
    }

    @Test(arguments: [["A", " A "], ["  "], [CodexAsyncQuestionParser.freeformOptionKey], []])
    func unsafeOptionKeysNeverBecomeDuplicateButtons(_ options: [String]) throws {
        #expect(try modeForPrompt("可多选", options: options) == .freeText)
    }

    private func modeForPrompt(_ title: String, options: [String]) throws -> QuestionAnswerModeObservation {
        let item = try JSONSerialization.data(withJSONObject: [
            "type": "AgentMessage", "id": "call_1", "delivery": "async", "phase": "final_answer",
            "content": [["type": "Text", "text": title]],
            "questions": [["title": title, "options": options] as [String: Any]]
        ] as [String: Any])
        let parsed = parse(eventLine(item: String(decoding: item, as: UTF8.self)))
        guard case .activity(_, .userInput(let input))? = parsed.first?.payload,
              case .requested(.question(let request)) = input.update else {
            throw CocoaError(.coderReadCorrupt)
        }
        return try #require(request.prompt.questions.first).answerMode
    }

    @Test
    func multiQuestionAsyncMessageUsesIndexedQuestionKeys() {
        let line = eventLine(item: """
        {"type":"AgentMessage","id":"call_multi","content":[{"type":"Text","text":"t"}],"phase":"final_answer","delivery":"async","questions":[{"title":"First question"},{"title":"Second question","options":["A"]}]}
        """)

        let observations = parse(line)

        guard case .activity(_, .userInput(let ui))? = observations.first?.payload,
              case .requested(.question(let request)) = ui.update else {
            Issue.record("expected requested question")
            return
        }
        let keys = request.prompt.questions.map(\.questionKey)
        #expect(keys == [
            "[\"request_user_input_async\",\"call_multi\",0]",
            "[\"request_user_input_async\",\"call_multi\",1]",
        ])
    }

    @Test
    func plainAgentMessageStillEmitsProgress() {
        let line = eventLine(item: """
        {"type":"AgentMessage","id":"msg_1","content":[{"type":"Text","text":"Ordinary progress reply"}],"phase":"commentary","delivery":null,"questions":null}
        """)

        let observations = parse(line)

        #expect(observations.count == 1)
        guard case .turn(_, nil, .progress(let progress))? = observations.first?.payload else {
            Issue.record("expected progress")
            return
        }
        #expect(progress.text == "Ordinary progress reply")
    }

    @Test
    func markerUserMessageEmitsQuestionAnswersNotTurnStart() {
        // Real-device sample (rollout ordinal 207, the answer message produced by our external steer).
        let envelope = "<send_user_message_question_reply>\\n[{\\\"questionItemId\\\": \\\"[\\\\\\\"request_user_input_async\\\\\\\", \\\\\\\"call_nmdty6sOUyZa37ajClNO2sul\\\\\\\", 0]\\\", \\\"question\\\": \\\"Does the display and interaction of this round's async question match expectations? After sending I will keep sleeping for 600 seconds.\\\", \\\"answer\\\": \\\"Matches expectations\\\"}]\\n</send_user_message_question_reply>"
        let line = eventLine(item: """
        {"type":"UserMessage","id":"01a0c3ac-fea5-7401-8374-7b23f26956af","client_id":"b5a7b0d9","content":[{"type":"text","text":"\(envelope)","text_elements":[]}]}
        """)

        let observations = parse(line)

        #expect(observations.count == 1)
        guard case .activity(let parsedTurnKey, .userInput(let ui))? = observations.first?.payload else {
            Issue.record("expected userInput observation, got \(observations)")
            return
        }
        #expect(parsedTurnKey == turnKey)
        // requestKey = the message entry id embedded in the identity string (reduces back to the question request).
        #expect(ui.requestKey == "call_nmdty6sOUyZa37ajClNO2sul")
        guard case .questionAnswers(let answers) = ui.update else {
            Issue.record("expected questionAnswers update")
            return
        }
        #expect(answers.answers.count == 1)
        #expect(answers.answers[0].answer == "Matches expectations")
        #expect(
            answers.answers[0].questionKey
                == "[\"request_user_input_async\", \"call_nmdty6sOUyZa37ajClNO2sul\", 0]"
        )
    }
}
