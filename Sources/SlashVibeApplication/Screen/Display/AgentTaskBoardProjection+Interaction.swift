import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// The interaction part of a task card: which questions a card shows, their options, and when the user is handed off to the Mac
/// (design/reduction.md "Requests").
extension AgentTaskBoardProjection {

    /// The option key that asks for the previous question of a card.
    static let screenBackOptionKey = "screen-question-back"

    static func interaction(
        for presence: AgentPresence,
        questionProgress: ScreenQuestionProgress?
    ) -> TaskCardInteractionSnapshot? {
        let cardID = cardID(for: presence.id)
        if let plan = presence.inputInbox.pendingPlanApprovals.first {
            return hostInteraction(
                cardID: cardID,
                requestID: plan.id.requestKey,
                question: "Plan complete. Review and approve on Mac."
            )
        }
        if let approval = presence.inputInbox.pendingApprovals.first {
            if approval.responseCapability == .writeBack,
               let interaction = approvalInteraction(for: approval, cardID: cardID, canOpen: presence.jumpAnchor != nil) {
                return interaction
            }
            return hostInteraction(
                cardID: cardID,
                requestID: approval.id.requestKey,
                question: approval.prompt.reason ?? "Review this approval on Mac."
            )
        }
        // A user action (an MCP form, sign-in or verification) is completed in the agent's own window, so the card hands off.
        if let action = presence.inputInbox.pendingUserActions.first {
            return hostInteraction(
                cardID: cardID,
                requestID: interactionKey(action.id),
                question: action.prompt.message
            )
        }
        if let request = presence.inputInbox.nextQuestion,
           let question = firstUnansweredQuestion(in: request, inbox: presence.inputInbox) {
            let progress = questionProgress?.request == request ? questionProgress : nil
            if request.anchor.isBlocking
                ? screenHandoffReason(for: request, inbox: presence.inputInbox) == nil
                : request.responseCapability == .writeBack,
               request.prompt.questions.count <= Int(UInt16.max),
               let current = answerableQuestion(
                   in: request,
                   inbox: presence.inputInbox,
                   progress: progress,
                   cardID: cardID) {
                let metadata = TaskCardWaitingMetadata(
                    index: UInt16(current.index + 1),
                    total: UInt16(request.prompt.questions.count),
                    canSkip: current.nextUnansweredIndex != nil,
                    canOpen: presence.jumpAnchor != nil,
                    completingOnMac: false
                )
                return waitingInteraction(
                    for: request, cardID: cardID, current: current, draft: progress?.draft(for: current),
                    metadata: metadata)
            }
            return hostInteraction(
                cardID: cardID,
                requestID: request.id.requestKey,
                question: question.text,
                questionType: questionType(of: question)
            )
        }
        if presence.jumpAnchor != nil {
            return hostInteraction(
                cardID: cardID,
                requestID: presence.id.productSessionID,
                question: "Open this session on Mac."
            )
        }
        return nil
    }

    static func questionType(of question: QuestionItem) -> TaskCardQuestionType {
        if case .freeText = question.answerMode { return .freeText }
        return .openOnMac
    }

    /// A question that can be answered on the Screen: a synchronous question is taken by cursor, and for an asynchronous question the next unanswered one is taken.
    struct ScreenAnswerableQuestion {
        let index: Int
        let nextUnansweredIndex: Int?
        let question: QuestionItem
        let options: [QuestionOption]
        let waitingID: UInt64
    }

    static func answerableQuestion(
        in request: QuestionRequest,
        inbox: UserInputInbox,
        progress: ScreenQuestionProgress?,
        cardID: String
    ) -> ScreenAnswerableQuestion? {
        guard request.responseCapability == .writeBack else { return nil }
        let questions = request.prompt.questions
        let cursor = progress?.cursor ?? 0
        guard questions.indices.contains(cursor) else { return nil }
        let observed = inbox.questionAnswers[request.id] ?? [:]
        func unanswered(_ index: Int) -> Bool {
            let id = questions[index].id
            return request.anchor.isBlocking ? progress?.stagedAnswers[id] == nil : observed[id] == nil
        }

        // Back can revisit a confirmed choice. Async answers already accepted at the source are final.
        let index: Int
        if request.anchor.isBlocking {
            index = cursor
        } else {
            guard let pending = questions.indices.dropFirst(cursor).first(where: unanswered)
                    ?? questions.indices.first(where: unanswered) else { return nil }
            index = pending
        }
        let question = questions[index]
        guard let options = answerOptions(for: question) else { return nil }
        // The last gap can be anywhere in the group. Skip and Confirm use the same order.
        let next = questions.indices.dropFirst(index + 1).first(where: unanswered)
            ?? questions.indices.prefix(index).first(where: unanswered)
        return ScreenAnswerableQuestion(
            index: index,
            nextUnansweredIndex: next,
            question: question,
            options: options,
            waitingID: waitingID(for: question, cardID: cardID)
        )
    }

    /// Answer options for a question on the Screen: single or multiple choice, 1 to 6 items (Other takes one); other question types cannot be answered.
    /// The upper limit matches the option count of field 8.
    static func answerOptions(for question: QuestionItem) -> [QuestionOption]? {
        switch question.answerMode {
        case .freeText:
            return nil
        case .singleChoice(let options), .multipleChoice(let options):
            guard (1...6).contains(options.count) else { return nil }
            return options
        }
    }

    /// Why the Screen hands a question request to the Mac; nil when it can take the answer. A synchronous group is submitted
    /// all at once, so one question the Screen cannot answer hands off the whole group; an asynchronous request is submitted
    /// question by question, so only its next unanswered question counts.
    static func screenHandoffReason(for request: QuestionRequest, inbox: UserInputInbox) -> String? {
        guard request.responseCapability == .writeBack else {
            return "capability=\(request.responseCapability)"
        }
        let next = firstUnansweredQuestion(in: request, inbox: inbox)
        for (index, question) in request.prompt.questions.enumerated()
        where (request.anchor.isBlocking || question.id == next?.id) && answerOptions(for: question) == nil {
            switch question.answerMode {
            case .freeText:
                return "question\(index)=freeText"
            case .singleChoice(let options), .multipleChoice(let options):
                return "question\(index)=options\(options.count)"
            }
        }
        return nil
    }

    static func firstUnansweredQuestion(
        in request: QuestionRequest,
        inbox: UserInputInbox
    ) -> QuestionItem? {
        let answers = inbox.questionAnswers[request.id] ?? [:]
        return request.prompt.questions.first { answers[$0.id] == nil }
    }

    /// A reused question key must not let an old selection bitmap answer a different ordered list.
    static func waitingID(for question: QuestionItem, cardID: String) -> UInt64 {
        var fields = [question.id.questionKey, question.text]
        switch question.answerMode {
        case .singleChoice: fields.append("single")
        case .multipleChoice: fields.append("multiple")
        case .freeText: fields.append("text")
        }
        for option in answerOptions(for: question) ?? [] {
            fields.append(contentsOf: [option.id.optionKey, option.label, option.allowsFreeform ? "1" : "0"])
        }
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return waitingID(for: question.id.requestID, cardID: cardID, questionKey: key)
    }

    private static func interactionKey(_ id: UserInputID) -> String {
        "\(id.turnID.turnKey)\u{0}\(id.requestKey)"
    }

    private static func waitingID(for requestID: UserInputID, cardID: String, questionKey: String) -> UInt64 {
        TaskCardInteractionIdentifiers.waitingID(
            taskID: cardID,
            requestID: interactionKey(requestID),
            question: questionKey
        )
    }

    /// A card spans turns. Only the particular handoff on the applied board can acknowledge a reply.
    static func replyWait(in presence: AgentPresence, shownBy interaction: TaskCardInteractionSnapshot?) -> UserInputID? {
        guard let interaction, interaction.kind == .hostHandoff,
              let turn = presence.currentMainTurn,
              let action = turn.inputInbox.pendingUserActions.first,
              AgentObservationReducer.isReplyWait(action.id, on: turn),
              interaction.waitingID == waitingID(for: action.id, cardID: cardID(for: presence.id),
                                                 questionKey: action.prompt.message) else { return nil }
        return action.id
    }

    static func approvalInteraction(
        for request: ApprovalRequest, cardID: String, canOpen: Bool
    ) -> TaskCardInteractionSnapshot? {
        let operation: String
        switch request.prompt.operation {
        case .shell(let command):
            operation = command
        case .tool(let name, let input):
            operation = [name, input].compactMap { $0 }.joined(separator: "\n")
        case .mcpTool(let server, let tool, let input):
            operation = ["\(server)/\(tool)", input].compactMap { $0 }.joined(separator: "\n")
        case .described(let description):
            operation = description
        }
        // If field 8 would truncate the reviewed operation, keep the full review in the agent UI.
        guard !operation.isEmpty, operation.utf8.count <= 320,
              !operation.utf8.contains(0) else { return nil }

        let waiting = waitingID(for: request.id, cardID: cardID, questionKey: "approval:" + operation)
        let options = ScreenApproval.interactionOptions(waitingID: waiting)
        return TaskCardInteractionSnapshot(
            kind: .approval,
            waitingID: waiting,
            question: operation,
            options: options,
            waiting: TaskCardWaitingPresentation(
                questionType: .singleChoice,
                rightAction: .submitQuestion,
                metadata: TaskCardWaitingMetadata(
                    index: 1, total: 1, canSkip: false, canOpen: canOpen, completingOnMac: false
                )
            )
        )
    }

    static func hostInteraction(
        cardID: String,
        requestID: String,
        question: String,
        questionType: TaskCardQuestionType = .openOnMac,
        options: [(key: String, label: String)] = [("open-on-mac", "Open on Mac")]
    ) -> TaskCardInteractionSnapshot {
        let waitingID = TaskCardInteractionIdentifiers.waitingID(
            taskID: cardID,
            requestID: requestID,
            question: question
        )
        let projectedOptions = options.map { option in
            TaskCardInteractionOptionSnapshot(
                id: TaskCardInteractionIdentifiers.optionID(
                    waitingID: waitingID,
                    optionKey: option.key
                ),
                label: option.label,
                kind: .normal
            )
        }
        return TaskCardInteractionSnapshot(
            kind: .hostHandoff,
            waitingID: waitingID,
            question: question,
            options: projectedOptions,
            waiting: TaskCardWaitingPresentation(questionType: questionType, rightAction: .openOnMac)
        )
    }

    static func waitingInteraction(
        for request: QuestionRequest,
        cardID: String,
        current: ScreenAnswerableQuestion,
        draft: TaskCardWaitingDraft?,
        metadata: TaskCardWaitingMetadata
    ) -> TaskCardInteractionSnapshot {
        var projectedOptions = current.options.map { option in
            TaskCardInteractionOptionSnapshot(
                id: TaskCardInteractionIdentifiers.optionID(
                    waitingID: current.waitingID,
                    optionKey: option.id.optionKey
                ),
                label: option.label,
                kind: option.allowsFreeform ? .other : .normal
            )
        }
        // This kind of navigation item (back) is rendered only for the simulated screen; the wire encoding numbers by answer position and does not accept it.
        let includesBack = request.anchor.isBlocking && current.index > 0
        if includesBack {
            projectedOptions.append(TaskCardInteractionOptionSnapshot(
                id: TaskCardInteractionIdentifiers.navigationOptionID(
                    waitingID: current.waitingID,
                    action: screenBackOptionKey
                ),
                label: "Back",
                kind: .navigationBack
            ))
        }
        let questionType: TaskCardQuestionType =
            if case .multipleChoice = current.question.answerMode { .multipleChoice } else { .singleChoice }
        let rightAction: TaskCardRightAction
        if !request.anchor.isBlocking {
            rightAction = .submitQuestion
        } else if current.nextUnansweredIndex == nil {
            rightAction = .submitGroup
        } else {
            rightAction = .nextQuestion
        }
        return TaskCardInteractionSnapshot(
            kind: .waiting,
            waitingID: current.waitingID,
            question: current.question.text,
            options: projectedOptions,
            waiting: TaskCardWaitingPresentation(
                questionType: questionType,
                rightAction: rightAction,
                allowsPreviousQuestion: includesBack,
                draft: draft,
                metadata: metadata
            )
        )
    }
}
