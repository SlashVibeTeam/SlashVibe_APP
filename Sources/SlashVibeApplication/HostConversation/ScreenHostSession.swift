import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The input reader awaits only short decisions. No jump, calibration or frame
/// can hold the reader while waiting for another process or for presentation.
@HostConversationActor
final class ScreenHostSession {
    /// An open from the device has a result: `taken` being true means the host has taken over this session.
    typealias OpenSettledHandler = @Sendable (
        _ action: ScreenSemanticInteractionAction, _ bindingGeneration: EndpointBindingGeneration, _ taken: Bool
    ) -> Void

    private let scrollRouter: HostConversationScrollRouter?
    let binding: ScreenInputBinding
    private var connectionID: UUID?
    private var appliedOrder: [String] = []
    private(set) var published = PublishedInteractionBindings()
    private var previousNavigation: DisplayNavigationState?
    private let automaticFrames: Bool
    private var scroll = HostConversationScrollCoordinator()
    private var frameTask: Task<Void, Never>?
    private var calibrationTask: Task<Result<JumpAnchor, HostConversationScrollError>, Never>?
    private let onOpenSettled: OpenSettledHandler
    private let externalAppFocus: (any HostApplicationFocusPort)?
    private let jumpPort: (any JumpAnchorExecutionPort)?
    private let log: @Sendable (String, LogLevel) -> Void
    private(set) var handoff = HostSessionHandoffCoordinator() {
        didSet { binding.handoff = handoff }
    }
    private var jumpTask: Task<Void, Never>?

    nonisolated init(
        externalAppFocus: (any HostApplicationFocusPort)?,
        jumpPort: (any JumpAnchorExecutionPort)?,
        scrollRouter: HostConversationScrollRouter? = nil,
        automaticFrames: Bool = true,
        log: @escaping @Sendable (String, LogLevel) -> Void,
        binding: ScreenInputBinding = ScreenInputBinding(),
        onOpenSettled: @escaping OpenSettledHandler = { _, _, _ in }
    ) {
        self.externalAppFocus = externalAppFocus
        self.jumpPort = jumpPort
        self.log = log
        self.binding = binding
        self.scrollRouter = scrollRouter
        self.automaticFrames = automaticFrames
        self.onOpenSettled = onOpenSettled
    }

    deinit {
        jumpTask?.cancel()
        frameTask?.cancel()
        calibrationTask?.cancel()
    }

    func consume(_ observation: ScreenInboundObservation, grant: ScreenInputBinding.Grant,
                 requests: ScreenDisplayRequests, receivedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !Task.isCancelled, binding.grant?.connectionID == grant.connectionID else { return }
        synchronizeConnection(grant)
        if case .inputStateInvalidated = observation.event {
            cancelScroll()
            return
        }
        guard !grant.tutorial, binding.grant?.id == grant.id else { return }
        switch observation.event {
        case .navigationState(let state): observeNavigation(state)
        case .hostScroll(let directive): receive(directive, now: receivedAt)
        case .semanticInteraction(let action) where action.kind == .openHostSession:
            open(action, generation: observation.bindingGeneration, requests: requests)
        case .semanticInteraction(let action) where action.kind == .returnHostSession:
            requestReturn(action)
        default: preconditionFailure("Expected Screen host input")
        }
    }

    /// Use the same feed as the renderer. Receipt history identifies the
    /// displayed interaction, while the live source can only revoke it.
    private func open(_ action: ScreenSemanticInteractionAction, generation: EndpointBindingGeneration,
              requests: ScreenDisplayRequests) {
        guard jumpPort != nil,
              let rendered = published.binding(for: action),
              let content = requests.content,
              let anchor = content.openTarget(action, rendered: rendered, order: appliedOrder) else {
            log("rejected Screen host-session action: no current published target", .warning)
            onOpenSettled(action, generation, false)
            return
        }
        let fromWaiting = rendered.kind == .waiting || rendered.kind == .approval
        open(action: action, anchor: anchor, bindingGeneration: generation, openedFromWaiting: fromWaiting) {
            [weak self, connectionID] in
            guard let self, let grant = self.binding.grant, grant.connectionID == connectionID, !grant.tutorial,
                  self.published.binding(for: action) == rendered else { return false }
            return requests.content?.openTarget(action, rendered: rendered, order: self.appliedOrder) == anchor
        }
    }

    func open(
        action: ScreenSemanticInteractionAction,
        anchor: JumpAnchor,
        bindingGeneration: EndpointBindingGeneration?,
        openedFromWaiting: Bool = false,
        stillCurrent: @escaping () -> Bool = { true }
    ) {
        guard let jumpPort else { return }
        cancelScroll()
        let id = UUID()
        handoff.begin(id: id, action: action, anchor: anchor, openedFromWaiting: openedFromWaiting) {
            do { return try externalAppFocus?.captureExternalProcessIdentifier(beforeOpening: anchor) }
            catch {
                log("could not capture Screen return app: \(error)", .warning)
                return nil
            }
        }
        // Cancellation closes future submissions. Already submitted work
        // still drains in order, including a superseded intermediate jump.
        let previousJump = jumpTask
        previousJump?.cancel()
        jumpTask = Task { [weak self] in
            await previousJump?.value
            guard let self, self.handoff.owns(id) else { return }
            let outcome: HostSessionHandoffCoordinator.Outcome
            if !Task.isCancelled && stillCurrent() {
                do {
                    try await jumpPort.open(anchor)
                    guard self.handoff.owns(id) else { return }
                    outcome = !Task.isCancelled && stillCurrent() ? .opened : .stale(opened: true)
                } catch {
                    guard self.handoff.owns(id) else { return }
                    self.log(
                        "failed to open host session from Screen detail: task=\(action.taskID) target=\(anchor.kindName) \(error)",
                        .warning)
                    outcome = Task.isCancelled ? .stale(opened: false) : .failed
                }
            } else {
                outcome = .stale(opened: false)
            }
            guard self.binding.grant?.connectionID == self.connectionID,
                  let effect = self.handoff.finish(id, outcome: outcome) else { return }
            self.jumpTask = nil
            // A held gesture cannot gain permission after its jump failed or went stale.
            if outcome != .opened { self.stopMotion() }
            self.perform(effect)
            if outcome == .opened {
                self.log("opened host session from Screen detail: task=\(action.taskID) target=\(anchor.kindName)", .info)
            }
            if action.kind == .openHostSession, action.operationNumber != 0, let bindingGeneration {
                self.onOpenSettled(action, bindingGeneration, outcome == .opened)
            }
        }
    }

    @discardableResult
    func observeNavigation(_ state: DisplayNavigationState) -> Bool {
        if previousNavigation?.page != state.page || previousNavigation?.detailTaskID != state.detailTaskID {
            cancelScroll()
        }
        previousNavigation = state
        return handoff.observeNavigation(state)
    }

    // Connection reports and inbound observations arrive on different streams.
    // Whichever sees the new connection first retires the old one exactly once.
    func synchronizeConnection(_ grant: ScreenInputBinding.Grant) {
        guard connectionID != grant.connectionID else { return }
        reset()
        connectionID = grant.connectionID
    }

    func applied(_ board: TaskBoardSnapshot, number: UInt64) {
        appliedOrder = board.cards.map(\.id)
        published.record(board, sequence: number)
        if handoff.observeBoard(published) {
            jumpTask?.cancel()
            cancelScroll()
        }
    }

    @discardableResult
    func requestReturn(_ action: ScreenSemanticInteractionAction) -> Bool {
        guard let effect = handoff.requestReturn(action) else {
            log("ignored Screen host-session return: no matching successful handoff", .debug)
            return false
        }
        cancelScroll()
        perform(effect)
        return true
    }

    func reset() {
        jumpTask?.cancel()
        previousNavigation = nil
        appliedOrder.removeAll()
        published.removeAll()
        connectionID = nil
        cancelScroll()
        handoff.reset()
    }

    private func perform(_ effect: HostSessionHandoffCoordinator.Effect) {
        switch effect {
        case .idle: break
        case .calibrate(let anchor): calibrateAfterHandoff(for: anchor)
        case .restore(let pid): restore(processIdentifier: pid)
        }
    }

    private func restore(processIdentifier: pid_t?) {
        guard let processIdentifier else { return }
        guard let externalAppFocus else { return }
        do {
            try externalAppFocus.activate(processIdentifier: processIdentifier)
            log("requested application restoration after Screen ended host control", .info)
        } catch {
            log("failed to restore application after Screen ended host control: \(error)", .warning)
        }
    }

    // MARK: - Host scrolling

    /// A selectable question owns the joystick until its own handoff succeeds.
    func optionsOwnScroll(taskID: UInt64) -> Bool {
        published.hasSelectableWaitingOptions(forTaskID: taskID) && !handoff.controlsWaitingScroll(taskID: taskID)
    }

    private func canScroll(_ taskID: UInt64) -> Bool {
        let grant = binding.grant
        return grant?.connectionID == connectionID && grant?.tutorial != true
            && handoff.scrollAnchor(taskID: taskID, requireCompleted: true) != nil && !optionsOwnScroll(taskID: taskID)
    }

    func receive(_ directive: HostScrollDirective, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let scrollRouter else { return }
        if let target = directive.target, optionsOwnScroll(taskID: target.taskID) {
            cancelScroll()
            return
        }
        let anchor = directive.target.flatMap { handoff.scrollAnchor(taskID: $0.taskID, requireCompleted: false) }
        let previous = scroll.anchor
        let allowed = scroll.taskID.map(canScroll) ?? false
        switch scroll.receive(directive, anchor: anchor, allowed: allowed, now: now) {
        case .unchanged: return
        case .stop: endFrames(for: previous)
        case .rejected:
            endFrames(for: previous)
            log("host scroll start rejected: handoff missing", .warning)
        case .start:
            endFrames(for: previous)
            guard let anchor, scrollRouter.port(for: anchor) != nil else {
                log("host scroll start rejected: unsupported host", .warning)
                scroll.cancel()
                return
            }
            if let target = directive.target {
                log("host scroll start admitted task=\(target.taskID) snapshot=\(target.snapshotNumber)", .info)
            }
            guard automaticFrames else { return }
            frameTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.tick()
                    do { try await Task.sleep(for: .milliseconds(16)) }
                    catch { return }
                }
            }
        }
    }

    func cancelScroll() {
        calibrationTask?.cancel()
        calibrationTask = nil
        stopMotion()
        scrollRouter?.codex.resetTarget()
        scrollRouter?.claude.resetTarget()
    }

    private func endFrames(for anchor: JumpAnchor?) {
        frameTask?.cancel()
        frameTask = nil
        if let anchor, calibrationTask == nil { scrollRouter?.port(for: anchor)?.clearTarget() }
    }

    private func stopMotion() {
        endFrames(for: scroll.anchor)
        scroll.cancel()
    }

    func tick(now: TimeInterval? = nil) async {
        guard let task = scroll.taskID, let anchor = scroll.anchor,
              let port = scrollRouter?.port(for: anchor) else { return }
        let frame = scroll.revision
        do {
            switch scroll.nextFrame(allowed: canScroll(task), now: now ?? ProcessInfo.processInfo.systemUptime) {
            case .wait: return
            case .stop: stopMotion()
            case .prepare:
                try await prepare(port, anchor: anchor, frame: frame)
                guard scroll.revision == frame else { return }
                guard canScroll(task) else { stopMotion(); return }
                scroll.prepared(now: now ?? ProcessInfo.processInfo.systemUptime)
                log("host scroll target ready task=\(task)", .info)
            case .send(let pixels):
                try await port.scroll(pixels: pixels) {
                    self.scroll.revision == frame && self.canScroll(task)
                        && !self.scroll.expired(at: now ?? ProcessInfo.processInfo.systemUptime)
                }
            }
        } catch {
            guard scroll.revision == frame else { return }
            log("host conversation scroll stopped: \(error)", .warning)
            stopMotion()
        }
    }

    private func calibrateAfterHandoff(for anchor: JumpAnchor) {
        guard let port = scrollRouter?.port(for: anchor) else { return }
        calibrationTask?.cancel()
        calibrationTask = Task { [log] in
            guard !Task.isCancelled else { return .failure(.targetChanged) }
            do throws(HostConversationScrollError) {
                try await port.prepare(for: anchor)
                if !Task.isCancelled { log("host scroll calibrated after handoff", .info) }
                return .success(anchor)
            } catch {
                if !Task.isCancelled { log("host scroll calibration unavailable after handoff: \(error)", .warning) }
                return .failure(error)
            }
        }
    }

    private func prepare(
        _ port: any HostConversationScrollPort, anchor: JumpAnchor, frame: UInt64
    ) async throws(HostConversationScrollError) {
        if let calibrationTask {
            let result = await calibrationTask.value
            guard scroll.revision == frame, !calibrationTask.isCancelled,
                  let task = scroll.taskID, canScroll(task) else { throw .targetChanged }
            switch result {
            case .success(let calibrated):
                guard calibrated == anchor else { throw .targetChanged }
                self.calibrationTask = nil
                return
            case .failure(.targetChanged):
                // Retrying could bind the gesture to another window. Only a new
                // handoff can replace this result.
                throw .targetChanged
            case .failure:
                self.calibrationTask = nil
            }
        }
        try await port.prepare(for: anchor)
    }
}

private extension ScreenDisplay.Content {
    func openTarget(_ action: ScreenSemanticInteractionAction,
                    rendered: TaskCardInteractionSnapshot, order: [String]) -> JumpAnchor? {
        guard tutorial == nil else { return nil }
        let task = action.taskID
        if rendered.kind == .waiting || rendered.kind == .approval {
            guard rendered.waiting?.metadata?.canOpen == true, action.waitingID == rendered.waitingID,
                  !questions.contains(where: { card, progress in
                      progress.pending != nil && TaskCardInteractionIdentifiers.taskID(for: card) == task
                  }) else { return nil }
        } else {
            guard rendered.kind == .hostHandoff, rendered.waiting?.metadata?.canOpen != false,
                  action.waitingID == 0 || action.waitingID == rendered.waitingID else { return nil }
        }
        let board = projection.makeTaskBoard(
            from: snapshot, previousOrder: order, questionProgressByCardID: questions)
        let matches = board.cards.filter { TaskCardInteractionIdentifiers.taskID(for: $0.id) == task }
        guard matches.count == 1, matches.first?.interaction == rendered else { return nil }
        return AgentTaskBoardProjection.jumpAnchor(forTaskID: task, in: snapshot)
    }
}
