import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Screen revokes input on the same executor as window focus and the final event post.
/// A busy main loop delays frames. Releasing a session invalidates its jump immediately,
/// but the next OS jump must still wait for the old one.
@MainActor
final class ScreenHostSession {
    /// An open from the device has a result: `taken` being true means the host has taken over this session.
    typealias OpenSettledHandler = @Sendable (
        _ action: ScreenSemanticInteractionAction, _ bindingGeneration: EndpointBindingGeneration, _ taken: Bool
    ) -> Void

    private let scrollRouter: HostConversationScrollRouter?
    private let hasSelectableOptions: (UInt64) -> Bool
    private let automaticFrames: Bool
    private var scroll = HostConversationScrollCoordinator()
    private var frameTask: Task<Void, Never>?
    private var calibrationTask: Task<Result<JumpAnchor, HostConversationScrollError>, Never>?
    private let onOpenSettled: OpenSettledHandler
    private let externalAppFocus: (any HostApplicationFocusPort)?
    private let jumpPort: (any JumpAnchorExecutionPort)?
    private let log: @Sendable (String, LogLevel) -> Void
    private let onVoiceBlockChanged: @Sendable (UInt64?) -> Void
    private(set) var handoff = HostSessionHandoffCoordinator() {
        didSet { onVoiceBlockChanged(handoff.blockedTask) }
    }
    private var jumpTask: Task<Void, Never>?

    init(
        externalAppFocus: (any HostApplicationFocusPort)?,
        jumpPort: (any JumpAnchorExecutionPort)?,
        scrollRouter: HostConversationScrollRouter? = nil,
        hasSelectableOptions: @escaping (UInt64) -> Bool = { _ in false },
        automaticFrames: Bool = true,
        log: @escaping @Sendable (String, LogLevel) -> Void,
        onVoiceBlockChanged: @escaping @Sendable (UInt64?) -> Void = { _ in },
        onOpenSettled: @escaping OpenSettledHandler = { _, _, _ in }
    ) {
        self.externalAppFocus = externalAppFocus
        self.jumpPort = jumpPort
        self.log = log
        self.onVoiceBlockChanged = onVoiceBlockChanged
        self.scrollRouter = scrollRouter
        self.hasSelectableOptions = hasSelectableOptions
        self.automaticFrames = automaticFrames
        self.onOpenSettled = onOpenSettled
    }

    deinit {
        frameTask?.cancel()
        calibrationTask?.cancel()
    }

    var canOpen: Bool { jumpPort != nil }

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
        let previousJump = jumpTask
        jumpTask = Task { [weak self] in
            await previousJump?.value
            guard let self, self.handoff.owns(id) else { return }
            let outcome: HostSessionHandoffCoordinator.Outcome
            if stillCurrent() {
                do {
                    try await jumpPort.open(anchor)
                    guard self.handoff.owns(id) else { return }
                    outcome = stillCurrent() ? .opened : .stale(opened: true)
                } catch {
                    self.log("failed to open host session from Screen detail: \(error)", .warning)
                    outcome = .failed
                }
            } else {
                outcome = .stale(opened: false)
            }
            guard let effect = self.handoff.finish(id, outcome: outcome) else { return }
            self.jumpTask = nil
            // A held gesture cannot gain permission after its jump failed or went stale.
            if outcome != .opened { self.stopMotion() }
            self.perform(effect)
            if outcome == .opened { self.log("opened host session from Screen detail", .info) }
            if action.kind == .openHostSession, action.operationNumber != 0, let bindingGeneration {
                self.onOpenSettled(action, bindingGeneration, outcome == .opened)
            }
        }
    }

    @discardableResult
    func observeNavigation(_ state: DisplayNavigationState) -> Bool {
        handoff.observeNavigation(state)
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
            log("restored application after Screen ended host control", .info)
        } catch {
            log("failed to restore application after Screen ended host control: \(error)", .warning)
        }
    }

    // MARK: - Host scrolling

    /// A selectable question owns the joystick until its own handoff succeeds.
    func optionsOwnScroll(taskID: UInt64) -> Bool {
        hasSelectableOptions(taskID) && !handoff.controlsWaitingScroll(taskID: taskID)
    }

    private func canScroll(_ taskID: UInt64) -> Bool {
        handoff.scrollAnchor(taskID: taskID, requireCompleted: true) != nil && !optionsOwnScroll(taskID: taskID)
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
