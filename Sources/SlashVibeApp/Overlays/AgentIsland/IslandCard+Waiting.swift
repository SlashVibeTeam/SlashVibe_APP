import SlashVibeDomain

extension IslandCard {
    static func waitingAnswer(
        presence: AgentPresence,
        question: QuestionRequest,
        answeredQuestions: [QuestionID: String],
        tools: [IslandToolRow],
        subagents: [IslandSubagentRow],
        todoList: IslandTodoList?
    ) -> IslandCard {
        return IslandCard(
            id: .answer(question.id),
            sessionID: presence.id,
            product: presence.session.id.product,
            status: .needsAnswer,
            taskPrompt: presence.currentMainTurn?.taskPrompt,
            body: .answer(
                IslandAnswerBody(
                    request: question,
                    canWriteBack: question.responseCapability == .writeBack,
                    answeredQuestions: answeredQuestions
                )
            ),
            toolCount: tools.count,
            subagentCount: subagents.count,
            tools: tools,
            subagents: subagents,
            todoList: todoList,
            jumpAnchor: presence.jumpAnchor,
            title: presence.session.title,
            workingDirectory: presence.session.workingDirectory,
            workStartedAt: nil,
            turnProgressText: presence.currentMainTurn?.progress?.text
        )
    }
}
