import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Practice owns its UI callbacks and validates input against the practice board
/// the device actually applied. Live questions and host scrolling stay separate.
@MainActor
public final class ScreenTutorial {
    private let binding: ScreenInputBinding
    private let transport: any ScreenRuntimeTransport
    private let logHandler: @Sendable (String, LogLevel) -> Void
    private var boardAck = TutorialBoardAcknowledgement()
    private var bindings = PublishedInteractionBindings()
    private var inputSourceWasInvalidated = false
    private var lastLoggedInputCount: UInt32?

    public var tutorial: DeviceTutorialCoordinator? {
        didSet {
            oldValue?.invalidateVoiceAdmission = nil
            binding.setTutorial(tutorial != nil)
            tutorial?.invalidateVoiceAdmission = { [binding] in
                if let grant = binding.grant, grant.tutorial { binding.invalidateGestures(grant) }
            }
        }
    }

    nonisolated init(
        binding: ScreenInputBinding,
        transport: any ScreenRuntimeTransport,
        logHandler: @escaping @Sendable (String, LogLevel) -> Void
    ) {
        self.binding = binding
        self.transport = transport
        self.logHandler = logHandler
    }

    public var tutorialBoardAcknowledged: Bool {
        guard let grant = binding.grant, grant.policy.isReady,
              let sequence = boardAck.appliedSequence, sequence > grant.afterSequence else { return false }
        return binding.tutorialBoard != nil
    }

    func setTutorialBoard(_ board: TaskBoardSnapshot?) {
        var previous = binding.tutorialBoard
        previous?.generatedAt = board?.generatedAt ?? .distantPast
        let sequence = binding.setTutorialBoard(board)
        logHandler("tutorial board active=\(board != nil)", .info)
        if previous != board {
            boardAck.boardChanged(afterSequence: sequence)
            tutorial?.invalidateDeviceNavigation()
        }
    }

    func reset() {
        bindings.removeAll()
        boardAck.connectionChanged()
        inputSourceWasInvalidated = false
        lastLoggedInputCount = nil
        tutorial?.invalidateDeviceNavigation()
        tutorial?.setReady(false)
    }

    func applied(_ snapshot: DisplaySnapshot, number: UInt64, bindings: PublishedInteractionBindings) {
        guard let grant = binding.grant, grant.policy.isReady, snapshot.sequence > grant.afterSequence,
              let board = binding.tutorialBoard,
              boardAck.applied(sequence: snapshot.sequence, snapshotNumber: number,
                               showsBoard: snapshot.taskBoard == board) else { return }
        self.bindings = bindings
        tutorial?.acknowledgePracticeBoard()
    }

    public func applyTutorialInputDiagnostics(
        _ input: ScreenDebugInputDiagnostics,
        transportBindingGeneration generation: EndpointBindingGeneration
    ) {
        guard binding.grant?.policy.permitsDisplay(generation) == true, let tutorial else { return }
        if lastLoggedInputCount != input.submitted {
            lastLoggedInputCount = input.submitted
            logHandler("tutorial input diagnostics step=\(tutorial.snapshot.step) ready=\(tutorial.snapshot.ready) "
                + "inputReady=\(input.ready) submitted=\(input.submitted) last=\(input.lastSubmitted) resets=\(input.resets) "
                + "boardAcknowledged=\(tutorialBoardAcknowledged) applied=\(String(describing: boardAck.appliedSequence)) "
                + "minimum=\(boardAck.minimumSequence)", .info)
        }
        tutorial.inputDiagnostics(input)
    }

    /// The event that first displays practice is consumed even if it changes
    /// the current step before the interceptor returns to voice routing.
    public func routePhysicalControlEventForTutorial(_ event: PhysicalControlEvent) -> Bool {
        guard let tutorial else { return false }
        let wasStartPage = tutorial.snapshot.step == .collection
        let consumed = tutorial.consume(event)
        logHandler("tutorial input source=\(event.source) kind=\(event.kind) ready=\(tutorial.snapshot.ready) "
            + "step=\(tutorial.snapshot.step) consumed=\(consumed)", .info)
        return wasStartPage || consumed
    }

    func admitVoice(
        _ press: ScreenVoiceInputCoordinator.Press, after previous: ScreenVoiceInputCoordinator.Press?,
        grant: ScreenInputBinding.Grant, device: ScreenVoiceInputCoordinator
    ) {
        guard let tutorial else { return }
        let id = press.admit(after: previous, while: { binding.grant?.id == grant.id }) {
            tutorial.admitVoice {
                // Focus validation can itself block while the reader receives an up or loses its grant.
                guard binding.grant?.id == grant.id else { return nil }
                return device.reserveInput(delivery: .tutorialPreview, press: press) { [weak tutorial] id, gesture, completion in
                    tutorial?.receive(completion, id: id, gesture: gesture)
                }
            }
        }
        if let id { Task { await device.control.start(id: id) } }
    }

    func receive(_ observation: ScreenInboundObservation) {
        guard binding.grant?.policy.permitsDisplay(observation.bindingGeneration) == true, let tutorial else { return }
        switch observation.event {
        case .navigationState(let state):
            // Navigation can precede the board acknowledgement. Practice replays it when ready.
            tutorial.navigation(state)
        case .inputStateInvalidated:
            inputSourceWasInvalidated = true
        case .joystickDirection(let change):
            defer { inputSourceWasInvalidated = false }
            guard tutorialBoardAcknowledged else { return }
            let direction: PhysicalControlEventKind? = switch change.direction {
            case .up: .switchBoardPrevious
            case .down: .switchBoardNext
            case .center, .left, .right: nil
            }
            let previousCount = tutorial.snapshot.scrollCount
            tutorial.joystickDirection(direction, sourceChanged: inputSourceWasInvalidated)
            if tutorial.snapshot.scrollCount != previousCount {
                logHandler("tutorial raw joystick direction=\(direction?.rawValue ?? "center") "
                    + "scrollCount=\(tutorial.snapshot.scrollCount) step=\(tutorial.snapshot.step)", .info)
            }
        case .hostScroll(let directive):
            if let target = directive.target {
                logHandler("tutorial host scroll step=\(tutorial.snapshot.step) ready=\(tutorial.snapshot.ready) "
                    + "boardAcknowledged=\(tutorialBoardAcknowledged) task=\(target.taskID) snapshot=\(target.snapshotNumber) "
                    + "minimum=\(String(describing: boardAck.minimumSnapshotNumber))", .info)
                guard tutorialBoardAcknowledged, boardAck.showsCurrentBoard(snapshotNumber: target.snapshotNumber),
                      bindings.binding(forTaskID: target.taskID)?.kind == .hostHandoff else { return }
            }
            tutorial.hostScroll(directive)
        case .semanticInteraction(let action):
            handle(action, tutorial: tutorial, generation: observation.bindingGeneration)
        case .physicalInput, .txBattery, .sourceSwitchRequested:
            break
        }
    }

    private func handle(
        _ action: ScreenSemanticInteractionAction,
        tutorial: DeviceTutorialCoordinator,
        generation: EndpointBindingGeneration
    ) {
        guard action.kind != .returnHostSession else { return }
        guard let rendered = bindings.binding(for: action) else {
            logHandler("rejected tutorial action without a published task binding", .warning)
            transport.reportOutcome(action, .failed, bindingGeneration: generation, log: logHandler)
            return
        }
        guard tutorialBoardAcknowledged, boardAck.showsCurrentBoard(snapshotNumber: action.snapshotSequence) else {
            logHandler("tutorial dropped Screen action kind=\(action.kind) snapshot=\(action.snapshotSequence) "
                + "minimum=\(String(describing: boardAck.minimumSnapshotNumber)) acknowledged=\(tutorialBoardAcknowledged)", .info)
            return
        }
        guard Self.tutorialInteractionMatches(action, rendered: rendered) else { return }
        switch action.kind {
        case .submitWaitingOption:
            // A successful answer is acknowledged by the next practice board.
            guard let selection = ScreenCoordinator.selection(from: action, rendered: rendered),
                  tutorial.answer(selection, taskID: action.taskID, waitingID: action.waitingID) else {
                transport.reportOutcome(action, .failed, bindingGeneration: generation, log: logHandler)
                return
            }
        case .openHostSession:
            transport.reportOutcome(action, tutorial.semantic(action) ? .succeeded : .failed,
                                    bindingGeneration: generation, log: logHandler)
        case .previousQuestion, .skipQuestion, .returnHostSession:
            break
        }
    }

    nonisolated static func tutorialInteractionMatches(
        _ action: ScreenSemanticInteractionAction, rendered: TaskCardInteractionSnapshot
    ) -> Bool {
        switch action.kind {
        case .submitWaitingOption:
            guard rendered.kind == .waiting, rendered.waitingID == action.waitingID else { return false }
            guard action.choices == nil else { return true }
            return rendered.options.contains { $0.id == action.optionID && $0.kind == action.optionKind }
        case .openHostSession, .returnHostSession:
            return rendered.kind == .hostHandoff
        case .previousQuestion, .skipQuestion:
            return false
        }
    }
}
