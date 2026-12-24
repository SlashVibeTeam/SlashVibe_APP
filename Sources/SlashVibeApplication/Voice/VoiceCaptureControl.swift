import Foundation
import SlashVibeDomain

/// Synchronous admission belongs to the caller's turn, including a release or
/// cancellation that arrives before the capture actor has begun preparing.
struct VoiceCaptureReservation: Sendable {
    let id = UUID()
    let requestedAt = Date()
    let source: PhysicalControlSourceKind
    let delivery: VoiceCaptureDelivery
    var screenOwner: UUID? = nil
    var isReserved: Bool { screenOwner != nil || completion != nil }
    var isOrdinaryDictation: Bool { tutorial == nil && delivery == .focusedInput }
    let completion: (@MainActor @Sendable (VoiceSessionCompletion) -> Void)?
    let tutorial: (@MainActor @Sendable (VoiceSessionCompletion) -> Void)?
}

/// The lock protects admission, pending commands and paste confirmation. It never covers a callback,
/// microphone work, cancellation of a Task or a suspension. Only the capture actor
/// can change the runner. A termination can interrupt a suspended drain.
final class VoiceCaptureControl: @unchecked Sendable {
    enum Command { case press, release, end, cancel, interrupt }

    private let lock = NSLock()
    private var reservation: VoiceCaptureReservation?
    private var unconfirmedPaste = false
    private var started = false
    private var pending: [Command] = []
    private var draining = false
    private var termination: Command?
    private var recognition: Task<Void, Never>?
    @VoiceCaptureActor private var waiters: [CheckedContinuation<Void, Never>] = []
    private var phase: VoiceSessionState = .idle
    private var routingID: UUID?
    private var intercepted = false

    /// Confirmation belongs to the last settled take. The UI can deliver its
    /// completion later, even after a reset or the start of another recording.
    @discardableResult
    func consumePendingPaste() -> Bool {
        lock.withLock {
            defer { unconfirmedPaste = false }
            return unconfirmedPaste
        }
    }

    func setInterception(_ value: Bool) {
        lock.withLock {
            if intercepted != value, routingID != nil { routingID = UUID() }
            intercepted = value
        }
    }

    private let usageStatsStore: any UsageStatsStore
    private let historyRecorder: (any DictationSessionRecorder)?
    private let logHandler: @Sendable (String, LogLevel) -> Void
    private let makeRunner: @VoiceCaptureActor @Sendable (any VoiceCaptureSessionRunnerDelegate) -> VoiceCaptureSessionRunner
    @VoiceCaptureActor private lazy var runner = makeRunner(self)
    @MainActor weak var presentation: VoiceSessionCoordinator?

    init(
        usageStatsStore: any UsageStatsStore,
        historyRecorder: (any DictationSessionRecorder)?,
        logHandler: @escaping @Sendable (String, LogLevel) -> Void,
        makeRunner: @escaping @VoiceCaptureActor @Sendable (any VoiceCaptureSessionRunnerDelegate) -> VoiceCaptureSessionRunner
    ) {
        self.usageStatsStore = usageStatsStore
        self.historyRecorder = historyRecorder
        self.logHandler = logHandler
        self.makeRunner = makeRunner
    }

    var active: VoiceCaptureReservation? { lock.withLock { reservation } }
    var hasSession: Bool { lock.withLock { reservation != nil || phase == .failed } }
    var isRecordingInput: Bool {
        lock.withLock { reservation != nil && (!started || [.preparing, .connecting, .recording].contains(phase)) }
    }
    var isEnabled: Bool { lock.withLock { routingID != nil } }

    func setEnabled(_ enabled: Bool) {
        let stop = lock.withLock { () -> (UUID, Task<Void, Never>?)? in
            routingID = enabled ? UUID() : nil
            guard !enabled, let reservation, termination == nil,
                  !started || [.preparing, .connecting, .recording].contains(phase) else { return nil }
            termination = .cancel
            return (reservation.id, recognition)
        }
        if let (id, recognition) = stop {
            recognition?.cancel()
            Task { await terminate(id: id) }
        }
    }

    func reserve(_ capture: VoiceCaptureReservation, requireEnabled: Bool = true) throws(VoiceCaptureStartError) {
        let error: VoiceCaptureStartError? = lock.withLock {
            guard routingID != nil || !requireEnabled else { return .inactive }
            guard reservation == nil else { return .busy }
            reservation = capture
            unconfirmedPaste = false
            return nil
        }
        if let error { throw error }
    }

    @VoiceCaptureActor
    func start(_ capture: VoiceCaptureReservation) async {
        guard lock.withLock({ reservation?.id == capture.id && termination == nil }) else { return }
        runner.isTutorial = capture.tutorial != nil
        await runner.handleKeyDown(source: capture.source, delivery: capture.delivery)
    }

    func send(_ command: Command, id: UUID) {
        var revoke: Task<Void, Never>?
        let schedule = lock.withLock {
            guard reservation?.id == id, termination == nil else { return false }
            if command == .interrupt && started && phase == .finalizing { return false }
            if command == .cancel || command == .interrupt {
                termination = command
                if command == .cancel { revoke = recognition }
                return true
            }
            // At most one of each intent can be pending. A second press always
            // finishes a Screen take, and repeated releases cannot re-latch it.
            if !pending.contains(command) { pending.append(command) }
            return scheduleDrainLocked()
        }
        revoke?.cancel()
        guard schedule else { return }
        Task { @VoiceCaptureActor in
            if command == .cancel || command == .interrupt {
                await terminate(id: id)
            } else {
                await drain(id: id)
            }
        }
    }

    private func scheduleDrainLocked() -> Bool {
        guard started, !draining, !pending.isEmpty, termination == nil else { return false }
        draining = true
        return true
    }

    @VoiceCaptureActor
    private func drain(id: UUID) async {
        while let command = lock.withLock({ () -> Command? in
            guard reservation?.id == id else { return nil }
            guard termination == nil, !pending.isEmpty else {
                draining = false
                return nil
            }
            return pending.removeFirst()
        }) {
            switch command {
            case .press:
                // Never treat a late repeat as a fresh session after completion.
                if runner.session?.source == .screen, runner.session?.state != .failed {
                    await runner.requestEnd()
                }
            case .release: await runner.handleKeyUp()
            case .end: await runner.requestEnd()
            case .cancel, .interrupt: preconditionFailure("Termination bypasses the drain")
            }
        }
    }

    @VoiceCaptureActor
    private func terminate(id: UUID) async {
        guard let (capture, didStart, command) = lock.withLock({ () -> (VoiceCaptureReservation, Bool, Command)? in
            guard let reservation, reservation.id == id, let termination else { return nil }
            return (reservation, started, termination)
        }) else { return }
        if !didStart {
            captureRunnerDidComplete(VoiceSessionCompletion(
                kind: .cancelled, startedAt: capture.requestedAt, sessionDuration: 0, audio: nil
            ))
        } else if command == .interrupt {
            // A release may have already committed finalization between
            // enqueue and drain. Loss of the device cannot revoke that result.
            if runner.session?.state == .finalizing {
                lock.withLock { if reservation?.id == id { termination = nil } }
            } else {
                await runner.interrupt()
            }
        } else {
            await runner.cancel()
        }
    }

    @VoiceCaptureActor
    func dismissFailure() async {
        guard runner.session?.state == .failed, active == nil else { return }
        await runner.cancel()
    }

    /// Tutorial teardown must observe its callback even if capture settled between
    /// the cancellation request and this wait. Both paths join the same UI queue.
    @VoiceCaptureActor
    func waitForCompletion(id: UUID?) async {
        await withCheckedContinuation { continuation in
            if let id, active?.id == id {
                waiters.append(continuation)
            } else {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    /// The runner has finished delivery and released its resources. Only this
    /// actor can start the next take, so its snapshots cannot overtake this callback.
    @VoiceCaptureActor
    private func complete(_ completion: VoiceSessionCompletion, failed: Bool) -> (any DictationSessionRecorder)? {
        let capture = lock.withLock {
            defer {
                unconfirmedPaste = reservation?.isOrdinaryDictation == true && completion.outcome == .pasted
                reservation = nil
                started = false
                pending.removeAll()
                draining = false
                recognition = nil
                termination = nil
                if failed { phase = .failed }
            }
            return reservation
        }
        guard let capture else { return nil }
        let waiting = waiters
        waiters.removeAll()
        DispatchQueue.main.async { [weak self] in
            self?.presentation?.finishCompletion(completion, capture: capture)
            waiting.forEach { $0.resume() }
        }
        guard capture.isOrdinaryDictation else { return nil }
        if let result = completion.result {
            let settledAt = Date()
            Task { [weak self, usageStatsStore, logHandler] in
                do {
                    try await usageStatsStore.recordVoiceSession(
                        at: settledAt,
                        duration: completion.recordingDuration ?? completion.sessionDuration,
                        wordCount: UsageStatsWordCounter.wordCount(in: result.polished)
                    )
                    await self?.presentation?.usageDidPersist()
                } catch {
                    logHandler("voice usage persistence failed: \(error)", .warning)
                }
            }
        }
        return historyRecorder
    }
}

extension VoiceCaptureControl: VoiceCaptureSessionRunnerDelegate {
    @VoiceCaptureActor
    func captureRunnerDidStartRecognition(_ task: Task<Void, Never>) {
        let revoked = lock.withLock {
            recognition = task
            return termination == .cancel
        }
        if revoked { task.cancel() }
    }

    @VoiceCaptureActor
    func captureRunnerDidPublish(_ snapshot: VoiceSessionSnapshot) {
        let drainID = lock.withLock { () -> UUID? in
            phase = snapshot.state
            guard snapshot.state == .preparing else { return nil }
            started = true
            return scheduleDrainLocked() ? reservation?.id : nil
        }
        if let drainID { Task { await drain(id: drainID) } }
        DispatchQueue.main.async { [weak self] in self?.presentation?.publish(snapshot) }
    }

    @VoiceCaptureActor
    func captureRunnerDidComplete(_ completion: VoiceSessionCompletion) {
        guard let recorder = complete(completion, failed: false) else { return }
        Task { await recorder.recordSession(completion) }
    }

    @VoiceCaptureActor
    func captureRunnerDidCompleteFailure(_ completion: VoiceSessionCompletion) async -> Bool {
        guard let recorder = complete(completion, failed: true),
              let record = await recorder.recordSession(completion) else { return false }
        return await recorder.hasSavedRecording(record)
    }
}

extension VoiceCaptureControl {
    /// Bind an input to the live reservation before the caller schedules any work.
    /// Only a new recording needs to be started on the caller's ordered input path.
    func handleRecordingKey(
        _ event: PhysicalControlEvent, route: UUID? = nil,
        tutorial: (@MainActor @Sendable (VoiceSessionCompletion) -> Void)? = nil
    ) -> VoiceCaptureReservation? {
        let command: Command
        switch event.kind {
        case .toggleDictation: command = .end
        case .pushToTalkPressed: command = .press
        case .pushToTalkReleased: command = .release
        default: preconditionFailure("Expected a recording key")
        }
        var existingID: UUID?
        let newCapture = lock.withLock { () -> VoiceCaptureReservation? in
            if let route, routingID != route || intercepted { return nil }
            if let reservation {
                guard !reservation.isReserved, reservation.source == event.source,
                      route == nil || reservation.tutorial == nil, termination == nil else { return nil }
                // A toggle consumed during settlement must never start a later take.
                if command == .end, started && phase == .finalizing { return nil }
                existingID = reservation.id
                return nil
            }
            guard command != .release else { return nil }
            let capture = VoiceCaptureReservation(source: event.source, delivery: .focusedInput,
                                                  completion: nil, tutorial: tutorial)
            reservation = capture
            unconfirmedPaste = false
            return capture
        }
        if let existingID { send(command, id: existingID) }
        return newCapture
    }

    /// The resident reader must remain available for release while a window
    /// switch or other host action is queued. Tutorial admission stays ordered
    /// with all of that tutorial's input on the main queue.
    @VoiceCaptureActor
    func routePhysicalInput(_ event: PhysicalControlEvent) {
        let (route, intercept, capture) = lock.withLock { (routingID, intercepted, reservation) }
        guard let route else { return }
        if intercept {
            enqueueHostAction(event, route: route, intercepted: true)
            return
        }
        if event.kind == .toggleDictation || event.kind == .pushToTalkPressed || event.kind == .pushToTalkReleased {
            if let take = handleRecordingKey(event, route: route) { Task { await start(take) } }
            return
        }
        if let capture {
            guard !capture.isReserved, capture.tutorial == nil else { return }
            switch event.kind {
            case .pressSecondary: send(.end, id: capture.id); return
            case .dismissSelected: send(.cancel, id: capture.id); return
            default: break
            }
        }
        enqueueHostAction(event, route: route, intercepted: false)
    }

    private func enqueueHostAction(_ event: PhysicalControlEvent, route: UUID, intercepted: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.routingID == route }) else { return }
            // An idle confirm or cancel cannot become a command for a later take.
            if !intercepted, event.kind == .pressSecondary || event.kind == .dismissSelected, active != nil { return }
            presentation?.routePhysicalControlEvent(event)
        }
    }
}
