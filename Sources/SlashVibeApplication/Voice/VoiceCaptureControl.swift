import Foundation
import SlashVibeDeviceProtocols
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
    var isOrdinaryDictation: Bool { delivery == .focusedInput }
    let completion: (@Sendable (VoiceSessionCompletion) -> Void)?
    typealias TutorialCompletion = @MainActor @Sendable (UUID, TutorialVoiceCapture, VoiceSessionCompletion) -> Void
    var gesture: TutorialVoiceCapture = .pressed
    let tutorial: TutorialCompletion?
}

/// The lock protects admission, pending commands and paste confirmation. It never covers a callback,
/// microphone work, cancellation of a Task or a suspension. Only the capture actor
/// can change the runner. A termination can interrupt a suspended drain.
final class VoiceCaptureControl: @unchecked Sendable {
    enum Command { case press, release, tap, hold, end, cancel, interrupt }

    private let lock = NSLock()
    private var reservation: VoiceCaptureReservation?
    private var lastSettledID: UUID?
    private var unconfirmedPaste = false
    private var started = false
    private var pending: [Command] = []
    private var draining = false
    private var termination: Command?
    private var recognition: Task<Void, Never>?
    @VoiceCaptureActor private var waiters: [CheckedContinuation<Void, Never>] = []
    private var phase: VoiceSessionState = .idle
    let displayUpdates = EndpointStreamFanout<DisplayVoiceUpdate>(retainsLatest: true)
    let displayLevels = EndpointStreamFanout<[AudioLevelSample]>(retainsLatest: true)
    private var lastLevelAt: ContinuousClock.Instant?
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
    enum Event: Sendable {
        case snapshot(VoiceSessionSnapshot)
        case completed(VoiceSessionCompletion, VoiceCaptureReservation)
        case usagePersisted
        case hostAction(PhysicalControlEvent, route: UUID, intercepted: Bool)
        case barrier(CheckedContinuation<Void, Never>)
    }

    private var observer: (@Sendable (Event) -> Void)?

    func observe(_ receive: @escaping @Sendable (Event) -> Void) {
        lock.withLock {
            precondition(observer == nil, "Capture has one presentation observer")
            observer = receive
        }
    }

    private func emit(_ event: Event) {
        guard let receive = lock.withLock({ observer }) else {
            preconditionFailure("Connect the capture observer before routing input")
        }
        receive(event)
    }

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
        displayUpdates.yield(.init(activity: .idle, revision: 0))
    }

    var active: VoiceCaptureReservation? { lock.withLock { reservation } }
    // A complete take can fit between enqueue and delivery of a Screen key.
    var screenKeyTarget: ScreenInputCommand.Voice {
        lock.withLock {
            if let reservation { return .recording(reservation.id) }
            return .idle(after: lastSettledID)
        }
    }
    var hasSession: Bool { lock.withLock { reservation != nil || phase == .failed } }
    var isRecordingInput: Bool {
        lock.withLock { reservation != nil && (!started || [.preparing, .connecting, .recording].contains(phase)) }
    }
    var isEnabled: Bool { lock.withLock { routingID != nil } }

    func setEnabled(_ enabled: Bool) {
        let stop = lock.withLock { () -> (UUID, Task<Void, Never>?)? in
            routingID = enabled ? UUID() : nil
            if !enabled { resetLevels() }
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

    /// Freeze the tutorial destination with admission, even if its window closes before settlement.
    func reserve(
        source: PhysicalControlSourceKind, delivery: VoiceCaptureDelivery, screenOwner: UUID? = nil,
        requireEnabled: Bool = true, earlyCommand: Command? = nil,
        tutorial: VoiceCaptureReservation.TutorialCompletion? = nil,
        completion: (@Sendable (VoiceSessionCompletion) -> Void)? = nil
    ) throws(VoiceCaptureStartError) -> UUID {
        let result: Result<UUID, VoiceCaptureStartError> = lock.withLock {
            guard routingID != nil || !requireEnabled else { return .failure(.inactive) }
            guard reservation == nil else { return .failure(.busy) }
            let capture = VoiceCaptureReservation(source: source, delivery: delivery, screenOwner: screenOwner,
                                                  completion: completion, tutorial: tutorial)
            reservation = capture
            // A reader can target this ID as soon as the lock opens. Its next
            // press must follow the release already measured during admission.
            if let earlyCommand {
                precondition(earlyCommand == .tap, "Only a tap may survive delayed admission")
                enqueueLocked(earlyCommand, fromDevice: true)
            }
            unconfirmedPaste = false
            return .success(capture.id)
        }
        return try result.get()
    }

    /// Independent owners can start and settle a take while presentation is blocked.
    func begin(
        source: PhysicalControlSourceKind, delivery: VoiceCaptureDelivery, screenOwner: UUID? = nil,
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> UUID {
        let id = try reserve(source: source, delivery: delivery, screenOwner: screenOwner, completion: completion)
        Task { @VoiceCaptureActor in await start(id: id) }
        return id
    }

    @VoiceCaptureActor
    func start(id: UUID) async {
        // The runner publishes preparing on this actor before its first suspension.
        // A repeated start must never reach the runner as a second key down.
        let capture = lock.withLock { reservation?.id == id && !started && termination == nil ? reservation : nil }
        guard let capture else { return }
        await runner.handleKeyDown(source: capture.source, delivery: capture.delivery)
    }

    func send(_ command: Command, id: UUID, fromDevice: Bool = false) {
        var revoke: Task<Void, Never>?
        let schedule = lock.withLock {
            guard reservation?.id == id, termination == nil else { return false }
            if command == .interrupt && started && phase == .finalizing { return false }
            enqueueLocked(command, fromDevice: fromDevice)
            if command == .cancel { revoke = recognition }
            return termination != nil || scheduleDrainLocked()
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

    private func enqueueLocked(_ command: Command, fromDevice: Bool) {
        if reservation?.delivery == .tutorialPreview {
            reservation?.gesture.apply(command, deviceRecording: fromDevice && phase == .recording)
        }
        if command == .cancel || command == .interrupt {
            termination = command
        } else if !pending.contains(command) {
            // A second press finishes a Screen take, and repeated releases cannot re-latch it.
            pending.append(command)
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
            case .tap: runner.releaseMeasuredTap()
            case .hold, .end: await runner.requestEnd()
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
        if let id, active?.id == id {
            await withCheckedContinuation { waiters.append($0) }
        }
        await withCheckedContinuation { emit(.barrier($0)) }
    }

    /// The runner has finished delivery and released its resources. Only this
    /// actor can start the next take, so its snapshots cannot overtake this callback.
    @VoiceCaptureActor
    private func complete(_ completion: VoiceSessionCompletion, failed: Bool) -> (any DictationSessionRecorder)? {
        let capture = lock.withLock {
            defer {
                unconfirmedPaste = reservation?.isOrdinaryDictation == true && completion.outcome == .pasted
                lastSettledID = reservation?.id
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
        capture.completion?(completion)
        emit(.completed(completion, capture))
        waiters.forEach { $0.resume() }
        waiters.removeAll()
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
                    self?.emit(.usagePersisted)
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

    private func resetLevels() {
        lastLevelAt = nil
        displayLevels.yield([])
    }

    // One reader per audio source. Screen and overlay sample the same 24 bars at 20 Hz.
    func recordAudioLevel(_ level: AudioLevelSample) {
        lock.withLock {
            guard routingID != nil, let reservation, level.capturedAt >= reservation.requestedAt else { return }
            let now = ContinuousClock.now
            if let lastLevelAt, lastLevelAt.duration(to: now) < .milliseconds(50) { return }
            lastLevelAt = now
            var levels = displayLevels.retainedValue ?? []
            levels.append(level)
            if levels.count > 24 { levels.removeFirst(levels.count - 24) }
            displayLevels.yield(levels)
        }
    }

    @VoiceCaptureActor
    func captureRunnerDidPublish(_ snapshot: VoiceSessionSnapshot) {
        let drainID = lock.withLock { () -> UUID? in
            let previous = displayUpdates.retainedValue
            let activity = DisplayVoiceActivity(snapshot.state)
            let changed = previous?.activity != activity
            if changed, snapshot.state == .preparing { resetLevels() }
            displayUpdates.yield(.init(activity: activity, revision: (previous?.revision ?? 0) &+ (changed ? 1 : 0)))
            phase = snapshot.state
            guard snapshot.state == .preparing else { return nil }
            started = true
            return scheduleDrainLocked() ? reservation?.id : nil
        }
        if let drainID { Task { await drain(id: drainID) } }
        emit(.snapshot(snapshot))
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
        _ event: PhysicalControlEvent, route: UUID? = nil
    ) -> UUID? {
        let command: Command
        switch event.kind {
        case .toggleDictation: command = .end
        case .pushToTalkPressed: command = .press
        case .pushToTalkReleased: command = .release
        default: preconditionFailure("Expected a recording key")
        }
        var existingID: UUID?
        let newID = lock.withLock { () -> UUID? in
            if let route, routingID != route || intercepted { return nil }
            if let reservation {
                guard !reservation.isReserved, reservation.source == event.source,
                      termination == nil else { return nil }
                // A toggle consumed during settlement must never start a later take.
                if command == .end, started && phase == .finalizing { return nil }
                existingID = reservation.id
                return nil
            }
            guard command != .release else { return nil }
            let capture = VoiceCaptureReservation(source: event.source, delivery: .focusedInput,
                                                  completion: nil, tutorial: nil)
            reservation = capture
            unconfirmedPaste = false
            return capture.id
        }
        if let existingID { send(command, id: existingID) }
        return newID
    }

    /// The resident reader must remain available for release while a window
    /// switch or other host action is queued. Tutorial admission stays ordered
    /// with all of that tutorial's input on the main queue.
    @VoiceCaptureActor
    func routePhysicalInput(_ event: PhysicalControlEvent) {
        let (route, intercept, capture) = lock.withLock { (routingID, intercepted, reservation) }
        guard let route else { return }
        if intercept {
            emit(.hostAction(event, route: route, intercepted: true))
            return
        }
        if event.kind == .toggleDictation || event.kind == .pushToTalkPressed || event.kind == .pushToTalkReleased {
            if let id = handleRecordingKey(event, route: route) { Task { await start(id: id) } }
            return
        }
        if let capture {
            guard !capture.isReserved else { return }
            switch event.kind {
            case .pressSecondary: send(.end, id: capture.id); return
            case .dismissSelected: send(.cancel, id: capture.id); return
            default: break
            }
        }
        emit(.hostAction(event, route: route, intercepted: false))
    }

    /// An idle confirm or cancel cannot become a command for a later take.
    func canRouteHostAction(_ event: PhysicalControlEvent, route: UUID, intercepted: Bool) -> Bool {
        lock.withLock {
            guard routingID == route else { return false }
            if !intercepted, event.kind == .pressSecondary || event.kind == .dismissSelected {
                return reservation == nil
            }
            return true
        }
    }
}
