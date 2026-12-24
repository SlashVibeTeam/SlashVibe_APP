import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeApplication

@Suite
struct PublishedInteractionBindingsTests {
    private func interaction(kind: TaskCardInteractionKind = .hostHandoff) -> TaskCardInteractionSnapshot {
        TaskCardInteractionSnapshot(kind: kind, waitingID: 1, question: "q", options: [])
    }

    private func card(_ id: String, interaction: TaskCardInteractionSnapshot?) -> TaskCardSnapshot {
        TaskCardSnapshot(id: id, providerCode: .codexApp, title: id, boardState: .run,
                         progressText: "…", interaction: interaction)
    }

    private func taskID(_ cardID: String) -> UInt64 {
        TaskCardInteractionIdentifiers.taskID(for: cardID)
    }

    @Test
    func latestAppliedBoardWinsAndVanishedCardDropsOut() {
        var bindings = PublishedInteractionBindings()
        bindings.record(TaskBoardSnapshot(cards: [card("codex:a", interaction: interaction())]))
        #expect(bindings.binding(forTaskID: taskID("codex:a")) == interaction())
        #expect(bindings.binding(forTaskID: taskID("codex:b")) == nil)

        bindings.record(TaskBoardSnapshot(cards: [card("codex:b", interaction: interaction())]))
        #expect(bindings.binding(forTaskID: taskID("codex:a")) == nil)
        #expect(bindings.binding(forTaskID: taskID("codex:b")) == interaction())

        bindings.record(nil)
        #expect(bindings.binding(forTaskID: taskID("codex:b")) == nil)
    }

    @Test(arguments: [true, false])
    func duplicateTaskIDAcrossCardsIsNeverBound(secondIsInteractive: Bool) {
        var bindings = PublishedInteractionBindings()
        bindings.record(TaskBoardSnapshot(cards: [
            card("codex:a", interaction: interaction()),
            card("codex:a", interaction: secondIsInteractive ? interaction(kind: .waiting) : nil),
        ]))
        #expect(bindings.binding(forTaskID: taskID("codex:a")) == nil)
    }

    @Test
    func cardWithoutInteractionIsNotBound() {
        var bindings = PublishedInteractionBindings()
        bindings.record(TaskBoardSnapshot(cards: [card("codex:a", interaction: nil)]))
        #expect(bindings.binding(forTaskID: taskID("codex:a")) == nil)
    }

    @Test
    func selectableWaitingBlocksOnlyItsOwnTaskUntilAppliedQuestionEnds() {
        var bindings = PublishedInteractionBindings()
        let waiting = TaskCardInteractionSnapshot(
            kind: .waiting, waitingID: 1, question: "Continue?",
            options: [TaskCardInteractionOptionSnapshot(id: 2, label: "Yes", kind: .normal)]
        )
        bindings.record(TaskBoardSnapshot(cards: [
            card("codex:a", interaction: waiting),
            card("codex:b", interaction: interaction()),
        ]))
        #expect(bindings.hasSelectableWaitingOptions(forTaskID: taskID("codex:a")))
        #expect(!bindings.hasSelectableWaitingOptions(forTaskID: taskID("codex:b")))

        bindings.record(TaskBoardSnapshot(cards: [card("codex:a", interaction: interaction())]))
        #expect(!bindings.hasSelectableWaitingOptions(forTaskID: taskID("codex:a")))

        bindings.record(nil)
        #expect(!bindings.hasSelectableWaitingOptions(forTaskID: taskID("codex:a")))
    }

    @Test
    func waitingWithoutOptionsDoesNotClaimVerticalSelection() {
        var bindings = PublishedInteractionBindings()
        bindings.record(TaskBoardSnapshot(cards: [
            card("codex:a", interaction: interaction(kind: .waiting)),
        ]))
        #expect(!bindings.hasSelectableWaitingOptions(forTaskID: taskID("codex:a")))
    }

    @Test
    func aBitmapFromAnOlderOptionOrderIsRejectedButUnrelatedUpdatesDoNotInvalidateIt() {
        var bindings = PublishedInteractionBindings()
        let metadata = TaskCardWaitingMetadata(index: 1, total: 2, canSkip: true, canOpen: true, completingOnMac: false)
        let options = [
            TaskCardInteractionOptionSnapshot(id: 2, label: "A", kind: .normal),
            TaskCardInteractionOptionSnapshot(id: 3, label: "B", kind: .normal),
        ]
        var waiting = TaskCardInteractionSnapshot(
            kind: .waiting, waitingID: 1, question: "Choose",
            options: options, waiting: TaskCardWaitingPresentation(
                questionType: .singleChoice, rightAction: .nextQuestion, metadata: metadata))
        func action(viewed: UInt64) -> ScreenSemanticInteractionAction {
            ScreenSemanticInteractionAction(
                kind: .submitWaitingOption, taskID: taskID("codex:a"),
                snapshotSequence: viewed, waitingID: 1, choices: 1, operationNumber: 1)
        }

        bindings.record(TaskBoardSnapshot(cards: [card("codex:a", interaction: waiting)]), sequence: 11)
        bindings.record(TaskBoardSnapshot(cards: [card("codex:a", interaction: waiting)]), sequence: 12)
        #expect(bindings.binding(for: action(viewed: 11)) == waiting)

        waiting.options = Array(options.reversed())
        bindings.record(TaskBoardSnapshot(cards: [card("codex:a", interaction: waiting)]), sequence: 13)
        #expect(bindings.binding(for: action(viewed: 11)) == nil)
        #expect(bindings.binding(for: action(viewed: 13)) == waiting)
    }
}
