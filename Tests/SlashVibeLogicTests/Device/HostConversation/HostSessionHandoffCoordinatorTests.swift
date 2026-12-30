import Foundation
import os
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols

@HostConversationActor
@Suite
struct HostSessionHandoffCoordinatorTests {
    @Test(.bug(id: "early-return-failed-open"))
    func returningBeforeAnOpenFailsUnblocksTheNextDictation() {
        var handoff = HostSessionHandoffCoordinator()
        let id = UUID()
        handoff.begin(id: id, action: action(1), anchor: anchor(1), openedFromWaiting: true) { 42 }
        let early = handoff.requestReturn(action(1, returning: true))
        #expect(early == .idle)
        let failure = handoff.finish(id, outcome: .failed)
        #expect(failure == .idle)
        #expect(!handoff.shouldBlockVoiceStart(taskID: 1, activity: .idle))
    }

    @Test
    nonisolated func aRepeatedOpenOfTheSameTaskCannotRestoreOrCalibrateItsPredecessor() {
        var handoff = HostSessionHandoffCoordinator()
        let first = UUID(), next = UUID()
        let anchor = JumpAnchor.application(.codexThread(id: "same"))
        let open = ScreenSemanticInteractionAction(
            kind: .openHostSession, taskID: 1, snapshotSequence: 1, operationNumber: 0)
        handoff.begin(id: first, action: open, anchor: anchor, openedFromWaiting: false) { 100 }
        handoff.begin(id: next, action: open, anchor: anchor, openedFromWaiting: false) { 200 }
        let stale = handoff.finish(first, outcome: .opened)
        #expect(stale == nil)
        #expect(handoff.voiceInputTarget(for: 1) == .unresolvedDetail)
        let earlyReturn = handoff.requestReturn(ScreenSemanticInteractionAction(
            kind: .returnHostSession, taskID: 1, snapshotSequence: 9, operationNumber: 0))
        #expect(earlyReturn == .idle)
        let effect = handoff.finish(next, outcome: .opened)
        #expect(effect == .restore(100))
        #expect(handoff.voiceInputTarget(for: 1) == nil)
    }

    @Test
    func onlyMatchingUnreadyHandoffBlocksNewVoiceCapture() async throws {
        let coordinator = makeCoordinator(HandoffFocusDouble(), HandoffJumpDouble())
        #expect(!coordinator.handoff.shouldBlockVoiceStart(taskID: nil, activity: .idle))
        #expect(!coordinator.handoff.shouldBlockVoiceStart(taskID: 1, activity: .idle))

        let jump = HandoffJumpDouble()
        let input = ScreenInputBinding()
        let pending = ScreenHostSession(
            externalAppFocus: HandoffFocusDouble(), jumpPort: jump, log: { _, _ in },
            binding: input)
        pending.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        let blocked = try #require(input.deferVoiceStart(voiceInput(taskID: 1, sequence: 1)))
        input.finishAdmission(blocked.id)
        #expect(input.deferVoiceStart(voiceInput(taskID: 2, sequence: 2)) == nil)
        #expect(pending.handoff.shouldBlockVoiceStart(taskID: 1, activity: .idle))
        #expect(pending.handoff.shouldBlockVoiceStart(taskID: 1, activity: .failed))
        #expect(!pending.handoff.shouldBlockVoiceStart(taskID: 2, activity: .idle))
        for activity in [DisplayVoiceActivity.preparing, .connecting, .recording, .finalizing] {
            #expect(!pending.handoff.shouldBlockVoiceStart(taskID: 1, activity: activity))
        }
        try await wait { jump.opened.count == 1 }
        jump.finish()
        try await wait { pending.handoff.voiceInputTarget(for: 1) == .focusedInput }
        // Finishing a jump while presentation is busy cannot authorize
        // the press that arrived before the jump succeeded.
        #expect(blocked.blocked)
        #expect(!pending.handoff.shouldBlockVoiceStart(taskID: 1, activity: .idle))
        #expect(input.deferVoiceStart(voiceInput(taskID: 1, sequence: 3)) == nil)
    }

    @Test
    func anEarlierAdmissionCannotReleaseTheVoicePressWaitingBehindIt() throws {
        let input = ScreenInputBinding()
        input.handoff.begin(id: UUID(), action: action(1), anchor: anchor(1), openedFromWaiting: false) { nil }
        let handoff = try #require(input.deferVoiceStart(voiceInput(taskID: 1, sequence: 1)))
        let first = try #require(input.deferVoiceStart(nil))
        input.finishAdmission(handoff.id)
        let second = try #require(input.deferVoiceStart(nil))
        input.finishAdmission(first.id)
        input.finishAdmission(second.id)
        #expect(input.deferVoiceStart(nil) == nil)
    }

    @Test
    func failedHandoffKeepsVoiceStartBlockedUntilItsOwnershipEnds() async throws {
        let jump = HandoffJumpDouble()
        let coordinator = makeCoordinator(HandoffFocusDouble(), jump)
        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        jump.finish(failing: true)
        try await wait { jump.completed == 1 }
        #expect(coordinator.handoff.shouldBlockVoiceStart(taskID: 1, activity: .idle))
        coordinator.requestReturn(action(1, returning: true))
        #expect(!coordinator.handoff.shouldBlockVoiceStart(taskID: 1, activity: .idle))
    }

    @Test
    func hostConversationUsesPasteAfterSuccessfulJumpAndAcrossReplyUpdates() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let coordinator = makeCoordinator(focus, jump)
        let resolver = VoiceTargetResolver(policy: .presentedDetail)
        resolver.record([1: .codexConversation(id: "thread-1")])
        let input = voiceInput(taskID: 1, sequence: 1)
        let localRoute = resolver.resolve(input, handoffTarget: coordinator.handoff.voiceInputTarget(for: 1))
        #expect(localRoute == .codexConversation(id: "thread-1"))

        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        #expect(resolver.resolve(input, handoffTarget: coordinator.handoff.voiceInputTarget(for: 1)) == .unresolvedDetail)
        try await wait { jump.opened.count == 1 }
        jump.finish()
        try await wait { coordinator.handoff.voiceInputTarget(for: 1) == .focusedInput }

        // The card's snapshot advances with reply text; the remote conversation is still the same.
        coordinator.observeNavigation(navigation(taskID: 1, sequence: 99))
        #expect(resolver.resolve(voiceInput(taskID: 1, sequence: 99), handoffTarget: coordinator.handoff.voiceInputTarget(for: 1)) == .focusedInput)
        #expect(localRoute == .codexConversation(id: "thread-1"))
        #expect(coordinator.handoff.voiceInputTarget(for: 2) == nil)
        coordinator.requestReturn(action(1, returning: true))
        #expect(resolver.resolve(input, handoffTarget: coordinator.handoff.voiceInputTarget(for: 1)) == .codexConversation(id: "thread-1"))
    }

    @Test
    func returnAndScrollIgnoreSnapshotSequenceDriftAfterHandoff() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let coordinator = makeCoordinator(focus, jump)
        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        jump.finish()
        try await wait { coordinator.handoff.scrollAnchor(taskID: 1, requireCompleted: true) == anchor(1) }
        coordinator.requestReturn(action(1, sequence: 9_999, returning: true))
        #expect(focus.restored == [100])
    }

    @Test(arguments: [0, 1])
    func leavingDetailForAnotherPageOrTaskRevokesHostInputButKeepsReturnAnchor(_ change: Int) async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let coordinator = makeCoordinator(focus, jump)
        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        jump.finish()
        try await wait { coordinator.handoff.voiceInputTarget(for: 1) == .focusedInput }
        let state = change == 0
            ? DisplayNavigationState(page: .list)
            : navigation(taskID: 2, sequence: 100)
        #expect(coordinator.handoff.scrollAnchor(taskID: 1, requireCompleted: true) == anchor(1))
        #expect(coordinator.observeNavigation(state))
        #expect(coordinator.handoff.voiceInputTarget(for: 1) == nil)
        #expect(coordinator.handoff.scrollAnchor(taskID: 1, requireCompleted: false) == nil)
        coordinator.observeNavigation(navigation(taskID: 1, sequence: 101))
        #expect(coordinator.handoff.voiceInputTarget(for: 1) == nil)
        #expect(coordinator.handoff.scrollAnchor(taskID: 1, requireCompleted: true) == nil)
        coordinator.requestReturn(action(1, returning: true))
        #expect(focus.restored == [100])
    }
    @Test
    func failedHostJumpDoesNotTurnIntoAnAutomaticPrompt() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let coordinator = makeCoordinator(focus, jump)
        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        jump.finish(failing: true)
        try await wait { jump.completed == 1 }
        #expect(coordinator.handoff.voiceInputTarget(for: 1) == .unresolvedDetail)
        #expect(coordinator.handoff.scrollAnchor(taskID: 1, requireCompleted: false) == nil)
        coordinator.requestReturn(action(1, returning: true))
        #expect(coordinator.handoff.voiceInputTarget(for: 1) == nil)
        #expect(focus.restored.isEmpty)
        coordinator.reset()
        #expect(coordinator.handoff.voiceInputTarget(for: 1) == nil)
    }

    @Test
    func aFailedOpenIsLoggedWithItsCardAndKindOfTargetButNoneOfTheTargetsIDs() async throws {
        let jump = HandoffJumpDouble()
        let logged = OSAllocatedUnfairLock(initialState: [String]())
        let coordinator = ScreenHostSession(
            externalAppFocus: HandoffFocusDouble(), jumpPort: jump,
            log: { line, level in
                guard level == .warning else { return }
                logged.withLock { $0.append(line) }
            })
        coordinator.open(
            action: action(7), anchor: .terminal(.appleTerminalTab(tty: "/dev/ttys042")), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        jump.finish(failing: true)
        try await wait { !logged.withLock { $0.isEmpty } }

        let line = try #require(logged.withLock { $0.first })
        #expect(line.contains("task=7 target=terminalTab"))
        #expect(!line.contains("ttys042"))
    }

    @Test
    func failedJumpAndResetDoNotRestoreAnUnrelatedApp() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let coordinator = makeCoordinator(focus, jump)
        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        coordinator.requestReturn(action(1, returning: true))
        jump.finish(failing: true)
        try await wait { jump.completed == 1 }
        #expect(focus.restored.isEmpty)
        coordinator.open(action: action(2), anchor: anchor(2), bindingGeneration: generation)
        try await wait { jump.opened.count == 2 }
        coordinator.reset()
        jump.finish()
        try await wait { jump.completed == 2 }
        coordinator.requestReturn(action(2, returning: true))
        #expect(focus.restored.isEmpty)
    }

    @Test
    func queuedJumpsCannotRunAfterReturn() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let coordinator = makeCoordinator(focus, jump)
        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        coordinator.open(action: action(2), anchor: anchor(2), bindingGeneration: generation)
        coordinator.open(action: action(3), anchor: anchor(3), bindingGeneration: generation)
        coordinator.requestReturn(action(3, returning: true))
        #expect(jump.opened == [anchor(1)])
        jump.finish()
        try await wait { jump.opened.count == 2 }
        #expect(jump.opened == [anchor(1), anchor(3)])
        #expect(focus.restored.isEmpty)
        jump.finish()
        try await wait { focus.restored == [100] }
        #expect(jump.completed == 2)
    }

    @Test
    func calibrationRunsOnlyAfterSuccessfulCurrentJump() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let port = ScrollPortDouble()
        let coordinator = ScreenHostSession(
            externalAppFocus: focus, jumpPort: jump,
            scrollRouter: HostConversationScrollRouter(codex: port, claude: port), log: { _, _ in }
        )
        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        #expect(port.prepared.isEmpty)
        jump.finish()
        try await wait { port.prepared == [anchor(1)] }
        coordinator.open(action: action(2), anchor: anchor(2), bindingGeneration: generation)
        try await wait { jump.opened.count == 2 }
        coordinator.requestReturn(action(2, returning: true))
        jump.finish()
        try await wait { jump.completed == 2 }
        #expect(port.prepared == [anchor(1)])
        coordinator.open(action: action(3), anchor: anchor(3), bindingGeneration: generation)
        try await wait { jump.opened.count == 3 }
        jump.finish(failing: true)
        try await wait { jump.completed == 3 }
        #expect(port.prepared == [anchor(1)])
    }

    @Test
    func connectionResetRevokesQueuedJumpAndLateCompletionOwnership() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let port = ScrollPortDouble()
        let coordinator = ScreenHostSession(
            externalAppFocus: focus, jumpPort: jump,
            scrollRouter: HostConversationScrollRouter(codex: port, claude: port), log: { _, _ in }
        )
        coordinator.open(action: action(1), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        coordinator.open(action: action(2), anchor: anchor(2), bindingGeneration: generation)
        coordinator.reset()
        jump.finish()
        try await wait { jump.completed == 1 }
        #expect(jump.opened == [anchor(1)])
        #expect(port.prepared.isEmpty)
        #expect(coordinator.handoff.voiceInputTarget(for: 1) == nil)
        #expect(coordinator.handoff.voiceInputTarget(for: 2) == nil)
        #expect(!coordinator.requestReturn(action(1, returning: true)))
        #expect(focus.restored.isEmpty)
        coordinator.open(action: action(3), anchor: anchor(3), bindingGeneration: generation)
        try await wait { jump.opened.count == 2 }
        #expect(coordinator.handoff.voiceInputTarget(for: 3) == .unresolvedDetail)
        jump.finish()
        try await wait { port.prepared == [anchor(3)] }
        #expect(coordinator.handoff.voiceInputTarget(for: 3) == .focusedInput)
    }

    private func makeCoordinator(_ focus: HandoffFocusDouble, _ jump: HandoffJumpDouble) -> ScreenHostSession {
        ScreenHostSession(externalAppFocus: focus, jumpPort: jump, log: { _, _ in })
    }

    private let generation = EndpointBindingGeneration(rawValue: 5)

    @Test
    func aSettledOpenReleasesDeviceNavigationWhileTheHostWindowIsBusy() {
        struct Port: ScreenUserActionResultPort {
            let sent = DispatchSemaphore(value: 0)
            let results = OSAllocatedUnfairLock(initialState: [(USBUserActionResult, EndpointBindingGeneration)]())

            func sendUserActionResult(
                _ result: USBUserActionResult, expectedGeneration: EndpointBindingGeneration
            ) async throws {
                results.withLock { $0.append((result, expectedGeneration)) }
                sent.signal()
            }
        }

        let port = Port()
        port.reportOutcome(action(1, operation: 7), .succeeded, bindingGeneration: generation, log: { _, _ in })
        #expect(port.sent.wait(timeout: .now() + 2) == .success)
        let first = port.results.withLock { $0.first }
        #expect(first?.0 == USBUserActionResult(kind: .openHostSession, operationNumber: 7,
                                                 taskID: 1, outcome: .succeeded))
        #expect(first?.1 == generation)
    }

    @Test
    func aDeviceOpenReportsItsOutcomeWhenTheJumpSettles() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        typealias Outcome = (operation: UInt32, task: UInt64, generation: EndpointBindingGeneration, taken: Bool)
        let received = OSAllocatedUnfairLock(initialState: [Outcome]())
        var outcomes: [Outcome] { received.withLock { $0 } }
        let coordinator = ScreenHostSession(
            externalAppFocus: focus, jumpPort: jump, log: { _, _ in },
            onOpenSettled: { action, generation, taken in
                received.withLock { $0.append((action.operationNumber, action.taskID, generation, taken)) }
            })

        // The jump has not finished: the device still keeps local navigation at this point.
        coordinator.open(action: action(1, operation: 7), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        #expect(outcomes.isEmpty)
        jump.finish()
        try await wait { outcomes.count == 1 }
        #expect(outcomes.first?.taken == true && outcomes.first?.operation == 7)
        #expect(outcomes.first?.task == 1 && outcomes.first?.generation == generation)
        coordinator.requestReturn(action(1, operation: 7))

        // A failed jump replies with failure; actions emitted by the simulated screen have no operation number, so no reply.
        coordinator.open(action: action(2, operation: 8), anchor: anchor(2), bindingGeneration: generation)
        try await wait { jump.opened.count == 2 }
        jump.finish(failing: true)
        try await wait { outcomes.count == 2 }
        #expect(outcomes.last?.taken == false && outcomes.last?.operation == 8)
        coordinator.requestReturn(action(2, operation: 8))

        coordinator.open(action: action(3), anchor: anchor(3), bindingGeneration: generation)
        try await wait { jump.opened.count == 3 }
        jump.finish()
        try await wait { coordinator.handoff.voiceInputTarget(for: 3) == .focusedInput }
        #expect(outcomes.count == 2)
    }

    @Test
    func aLateJumpFromAnOldWaitingQuestionDoesNotTakeOverTheNewQuestion() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        var currentQuestion = true
        let outcome = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let coordinator = ScreenHostSession(
            externalAppFocus: focus, jumpPort: jump, log: { _, _ in },
            onOpenSettled: { _, _, taken in outcome.withLock { $0 = taken } })
        coordinator.open(
            action: action(1, operation: 7), anchor: anchor(1), bindingGeneration: generation,
            openedFromWaiting: true, stillCurrent: { currentQuestion })
        try await wait { jump.opened.count == 1 }

        currentQuestion = false
        jump.finish()
        try await wait { outcome.withLock { $0 == false } }
        #expect(!coordinator.handoff.controlsWaitingScroll(taskID: 1))
        #expect(coordinator.handoff.voiceInputTarget(for: 1) == nil)
        #expect(focus.restored == [100])
    }

    @Test(.bug(id: "detail-handoff-after-question", "Host scrolling resumed without a new handoff after a question disappeared"))
    func aQuestionEndsOrdinaryDetailControlButKeepsTheOriginalReturn() {
        var card = TaskCardSnapshot(id: "codex:a", providerCode: .codexApp, title: "Task",
                                    boardState: .run, progressText: "Working")
        let task = TaskCardInteractionIdentifiers.taskID(for: card.id)
        let detail = TaskCardInteractionSnapshot(kind: .hostHandoff, waitingID: 1, question: "Open on Mac", options: [])
        var handoff = HostSessionHandoffCoordinator()
        let id = UUID()
        handoff.begin(id: id, action: action(task, operation: 7), anchor: anchor(1), openedFromWaiting: false) { 42 }
        _ = handoff.finish(id, outcome: .opened)

        var bindings = PublishedInteractionBindings()
        card.interaction = detail
        bindings.record(TaskBoardSnapshot(cards: [card]), sequence: 1)
        _ = handoff.observeBoard(bindings)
        #expect(handoff.scrollAnchor(taskID: task, requireCompleted: true) == anchor(1))
        card.interaction = TaskCardInteractionSnapshot(
            kind: .waiting, waitingID: 2, question: "Continue?", options: [.init(id: 3, label: "Yes", kind: .normal)])
        bindings.record(TaskBoardSnapshot(cards: [card]), sequence: 2)
        _ = handoff.observeBoard(bindings)
        #expect(handoff.voiceInputTarget(for: task) == nil)

        card.interaction = detail
        bindings.record(TaskBoardSnapshot(cards: [card]), sequence: 3)
        _ = handoff.observeBoard(bindings)
        #expect(handoff.scrollAnchor(taskID: task, requireCompleted: true) == nil)
        let returned = handoff.requestReturn(action(task, sequence: 3, returning: true, operation: 7))
        #expect(returned == .restore(42))
    }

    @Test
    func aReturnOnlyEndsTheOpenItNames() async throws {
        let focus = HandoffFocusDouble()
        let jump = HandoffJumpDouble()
        let coordinator = makeCoordinator(focus, jump)
        coordinator.open(action: action(1, operation: 7), anchor: anchor(1), bindingGeneration: generation)
        try await wait { jump.opened.count == 1 }
        jump.finish()
        try await wait { coordinator.handoff.voiceInputTarget(for: 1) == .focusedInput }

        // Operation number of another open, or another task: neither is the return of this takeover.
        #expect(!coordinator.requestReturn(action(1, operation: 8)))
        #expect(!coordinator.requestReturn(action(2, operation: 7)))
        #expect(coordinator.handoff.scrollAnchor(taskID: 1, requireCompleted: true) == anchor(1))

        #expect(coordinator.requestReturn(action(1, operation: 7)))
        #expect(coordinator.handoff.voiceInputTarget(for: 1) == nil)
        #expect(focus.restored == [100])
    }

    private func voiceInput(taskID: UInt64, sequence: UInt64) -> ScreenInputEvent {
        ScreenInputEvent(kind: .key1Down, sequence: 1, sampleMilliseconds: 100,
            target: USBInputReport.Target(taskID: taskID, snapshotNumber: sequence))
    }

    private func navigation(taskID: UInt64, sequence: UInt64) -> DisplayNavigationState {
        DisplayNavigationState(page: .detail, detailTaskID: taskID, viewedSnapshotNumber: sequence)
    }

    private func action(
        _ id: UInt64, sequence: UInt64? = nil, returning: Bool = false, operation: UInt32 = 0
    ) -> ScreenSemanticInteractionAction {
        ScreenSemanticInteractionAction(
            kind: returning ? .returnHostSession : .openHostSession, taskID: id,
            snapshotSequence: sequence ?? id, operationNumber: operation)
    }

    private func anchor(_ id: Int) -> JumpAnchor {
        .application(.codexThread(id: "thread-\(id)"))
    }

    private func wait(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: @escaping @HostConversationActor @Sendable () -> Bool
    ) async throws {
        try #require(
            await eventuallyHolds(sourceLocation: sourceLocation) { await condition() },
            sourceLocation: sourceLocation
        )
    }
}

@HostConversationActor
private final class HandoffFocusDouble: HostApplicationFocusPort {
    var currentPID: pid_t = 100
    var captureCount = 0
    var restored: [pid_t] = []
    func captureExternalProcessIdentifier(beforeOpening anchor: JumpAnchor) throws(HostApplicationFocusError) -> pid_t {
        captureCount += 1
        return currentPID
    }
    func activate(processIdentifier: pid_t) throws(HostApplicationFocusError) {
        restored.append(processIdentifier)
    }
}

@HostConversationActor
final class HandoffJumpDouble: JumpAnchorExecutionPort {
    var opened: [JumpAnchor] = []
    var completed = 0
    private var continuation: CheckedContinuation<Bool, Never>?

    func open(_ anchor: JumpAnchor) async throws(JumpAnchorExecutionError) {
        opened.append(anchor)
        let success = await withCheckedContinuation { continuation = $0 }
        completed += 1
        if !success { throw .executionFailed }
    }

    func finish(failing: Bool = false) {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: !failing)
    }
}
