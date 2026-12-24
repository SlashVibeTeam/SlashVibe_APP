import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The input reader commits the registry and grant in a single turn. The lock
/// also fences synchronous tutorial changes, host callbacks and stop against that turn.
final class ScreenInputBinding: @unchecked Sendable {
    struct Grant: Sendable {
        let id = UUID()
        // A gesture reset replaces id but keeps the connection. A disconnect
        // revokes both, even though the transport still reports the same generation.
        let connectionID: UUID
        let policy: DeviceEndpointPolicy
        let tutorial: Bool
    }

    private let lock = NSLock()
    // Only changes are emitted. The last two alternating values retain a disconnect
    // even if a reconnect arrives while the monitor is releasing a previous approval.
    private let route = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(2))
    private var inputAvailable = false
    var inputAvailability: AsyncStream<Bool> { route.stream }

    deinit {
        stepSubmission?.cancel()
        route.continuation.finish()
    }

    private var current: Grant?
    private var tutorial = false
    private var blockedTask: UInt64?
    private var pendingAdmission: UUID?

    private var stepSubmission: Task<Void, Never>?

    // A tutorial can take over while a mapped wait is sleeping, with no
    // subsequent key edge. Revoke at the change of grant itself. Cancellation
    // handlers can run synchronously, so never invoke them under the lock.
    private func changingGrant<Result>(_ update: () -> Result) -> Result {
        var expired: Task<Void, Never>?
        let result = lock.withLock {
            let previous = current?.id
            let result = update()
            if previous != current?.id {
                expired = stepSubmission
                stepSubmission = nil
            }
            return result
        }
        expired?.cancel()
        return result
    }

    @VoiceCaptureActor
    func submit(_ steps: [KeymapStep], to runner: KeymapStepRunner, for grant: Grant) {
        // The input reader is the only submitter. A revocation can race it
        // between cancelling the previous chain and registering the next.
        let previous = lock.withLock { current?.id == grant.id ? stepSubmission : nil }
        previous?.cancel()
        lock.withLock {
            guard current?.id == grant.id else { return }
            stepSubmission = runner.submit(steps, replacing: nil)
        }
    }

    func setBlockedTask(_ id: UInt64?) {
        lock.withLock { blockedTask = id }
    }

    // A still-queued host jump or inline question must be validated before
    // a following voice press. A release of an existing take never waits.
    func deferAdmission() -> UUID {
        let id = UUID()
        lock.withLock { pendingAdmission = id }
        return id
    }

    func finishAdmission(_ id: UUID) {
        lock.withLock { if pendingAdmission == id { pendingAdmission = nil } }
    }

    func canStartOrdinaryInput(task: UInt64?) -> Bool {
        lock.withLock { pendingAdmission == nil && (task == nil || task != blockedTask) }
    }

    var grant: Grant? { lock.withLock { current } }
    var isAwaitingAdmission: Bool { lock.withLock { pendingAdmission != nil } }

    struct Change: Sendable {
        let state: ScreenConnectionState
        let policy: DeviceEndpointPolicy
        let replacingGrant: Bool
    }

    func commit(_ state: ScreenConnectionState, to store: DeviceEndpointStore) -> Change? {
        changingGrant {
            guard !Task.isCancelled else { return nil }
            let ingestion = store.ingestScreenConnectionState(state)
            guard ingestion.accepted else { return nil }
            let policy = DeviceEndpointPolicy(registry: store.endpointRegistry,
                                              expectedBindingGeneration: state.bindingGeneration)
            let replacing = current?.policy.isReady != true || !policy.isReady
                || current?.policy.expectedBindingGeneration != policy.expectedBindingGeneration
            if replacing {
                if current != nil { publishAvailabilityLocked(false) }
                current = Grant(connectionID: UUID(), policy: policy, tutorial: tutorial)
                blockedTask = nil
                pendingAdmission = nil
            }
            publishAvailabilityLocked(policy.isReady && state.deviceInfo?.supportsInputReturn == true)
            var connection = state
            connection.phase = ScreenConnectionPhase(status: ingestion.currentEndpoint.status)
            connection.bindingGeneration = ingestion.currentBindingGeneration == .initial ? nil : ingestion.currentBindingGeneration
            return Change(state: connection, policy: policy, replacingGrant: replacing)
        }
    }

    private func publishAvailabilityLocked(_ available: Bool) {
        guard inputAvailable != available else { return }
        inputAvailable = available
        route.continuation.yield(available)
    }

    func setTutorial(_ value: Bool) {
        changingGrant {
            tutorial = value
            if let current {
                self.current = Grant(connectionID: current.connectionID, policy: current.policy, tutorial: value)
            }
        }
    }

    func invalidateGestures(_ grant: Grant) {
        changingGrant {
            guard current?.id == grant.id else { return }
            current = Grant(connectionID: grant.connectionID, policy: grant.policy, tutorial: tutorial)
        }
    }

    func revoke() {
        changingGrant {
            current = nil
            publishAvailabilityLocked(false)
        }
    }
}

/// One reader runs mapping, chords and timers in input order. Only admission
/// (handoff, tutorial or inline question), navigation and host actions need the UI.
@VoiceCaptureActor
final class ScreenInputPipeline {
    nonisolated let binding: ScreenInputBinding
    private let deviceVoice: ScreenVoiceInputCoordinator?
    private let txBatteryHandler: @Sendable (USBTXBattery, EndpointBindingGeneration) -> Void
    private let keymap: (@Sendable () -> Keymap)?
    private let frontmost: @Sendable () -> String?
    private let clock: any SleepClock
    enum Intent: Sendable {
        case control(PhysicalControlEventKind, ScreenInputEvent?, requiresIdle: Bool = false)
        case chord(Bool)
        case undo
        case builtin(KeymapBuiltin)
    }

    private weak var screen: ScreenCoordinator?
    private let supportsChord: Bool
    private let stepRunner: KeymapStepRunner?
    private let log: @Sendable (String, LogLevel) -> Void
    private var current: ScreenInputBinding.Grant?
    private var onDetail = false
    private var mapping = Keymap()
    private var application: String?
    private var resetting = false

    nonisolated init(
        binding: ScreenInputBinding,
        deviceVoice: ScreenVoiceInputCoordinator?,
        txBatteryHandler: @escaping @Sendable (USBTXBattery, EndpointBindingGeneration) -> Void,
        keymap: (@Sendable () -> Keymap)?,
        frontmost: @escaping @Sendable () -> String?,
        clock: any SleepClock,
        supportsChord: Bool,
        stepRunner: KeymapStepRunner?,
        log: @escaping @Sendable (String, LogLevel) -> Void
    ) {
        self.binding = binding
        self.txBatteryHandler = txBatteryHandler
        self.deviceVoice = deviceVoice
        self.keymap = keymap
        self.frontmost = frontmost
        self.clock = clock
        self.supportsChord = supportsChord
        self.stepRunner = stepRunner
        self.log = log
    }

    private lazy var router: ScreenInputRouter = {
        var chordHandler: (@VoiceCaptureActor (Bool) -> Void)?
        if supportsChord {
            chordHandler = { [weak self] pressed in self?.post(.chord(pressed)) }
        }
        return ScreenInputRouter(contextualHandler: { [weak self] kind, event in
            self?.route(kind, input: event)
        }, newConversationChordHandler: chordHandler, key3DoubleClickHandler: { [weak self] in
            self?.post(.undo)
        })
    }()

    private lazy var gate = KeymapInputGate(
        keymap: { [unowned self] in mapping },
        frontmostApp: { [unowned self] in application },
        screenOwnsCoreActions: { [unowned self] in onDetail },
        voiceActive: { [unowned self] in deviceVoice?.isRecordingInput == true },
        clock: clock
    ) { [weak self] output in
        guard let self else { return }
        switch output {
        case .forward(let input): router.handle(input)
        case .dispatch(let kind, let input): router.dispatch(kind, input: input)
        case .undo: router.undo()
        case .perform(.builtin(let builtin)): post(.builtin(builtin))
        case .perform(.steps(let steps)):
            // Admit at the input edge, including delayed holds. A replaced
            // gesture must never cancel a newer chain or run on another binding.
            guard let current, !resetting, binding.grant?.id == current.id else { return }
            guard let stepRunner else {
                log("Cannot run mapped steps without a keymap runner", .warning)
                return
            }
            binding.submit(steps, to: stepRunner, for: current)
        }
    }

    func receiveConnection(
        _ state: ScreenConnectionState, store: DeviceEndpointStore,
        screen: ScreenCoordinator, session: UUID
    ) {
        guard let change = binding.commit(state, to: store) else { return }
        if change.replacingGrant {
            reset(interrupt: true)
            deviceVoice?.clearPendingConfirmation()
        }
        // Mirror connection and input on the same FIFO as contextual host actions.
        // Neither reader waits for a redraw, even on the first ready of a new binding.
        DispatchQueue.main.async { [weak screen] in
            screen?.presentConnection(change, session: session)
        }
    }

    func receive(_ observation: ScreenInboundObservation, screen: ScreenCoordinator, session: UUID) {
        guard let grant = binding.grant,
              ScreenCoordinator.acceptsInboundObservation(observation, policy: grant.policy) else { return }
        if case .txBattery(let battery) = observation.event {
            txBatteryHandler(battery, observation.bindingGeneration)
            return
        }
        self.screen = screen
        if current?.id != grant.id {
            reset(interrupt: false)
            current = grant
        }
        // Navigation and semantic replies belong to the binding, even if the
        // controller subsequently establishes a new button baseline.
        let barrier: UUID?
        switch observation.event {
        case .semanticInteraction(let action) where action.kind == .openHostSession || action.kind == .returnHostSession:
            barrier = binding.deferAdmission()
        default: barrier = nil
        }
        DispatchQueue.main.async { [weak screen, binding] in
            defer { if let barrier { binding.finishAdmission(barrier) } }
            guard binding.grant?.connectionID == grant.connectionID else { return }
            screen?.presentObservation(observation, session: session)
        }
        switch observation.event {
        case .physicalInput(let input):
            if let keymap, !grant.tutorial {
                if gate.needsContext {
                    mapping = keymap()
                    application = mapping.bindings.contains { $0.app != nil } ? frontmost() : nil
                    guard binding.grant?.id == grant.id, !Task.isCancelled else { return }
                }
                gate.handle(input)
            } else {
                router.handle(input)
            }
        case .navigationState(let state): onDetail = state.page == .detail
        case .inputStateInvalidated:
            binding.invalidateGestures(grant)
            deviceVoice?.clearPendingConfirmation()
            reset(interrupt: true, preserveNavigation: true)
            current = binding.grant
        default: break
        }
    }

    func reset(interrupt: Bool, preserveNavigation: Bool = false) {
        if interrupt { deviceVoice?.interrupt() }
        resetting = true
        gate.reset()
        router.reset()
        resetting = false
        current = nil
        if !preserveNavigation { onDetail = false }
    }

    private func route(_ kind: PhysicalControlEventKind, input: ScreenInputEvent?) {
        // Balancing a legacy button callback on reset may never authorize a
        // physical microphone release. Device loss is an interruption.
        if resetting, deviceVoice != nil { return }
        guard resetting || binding.grant?.id == current?.id else { return }
        if let deviceVoice, current?.tutorial == false {
            if deviceVoice.handleActive(kind) { return }
            if kind == .pushToTalkPressed {
                if input?.otherCandidate == nil, binding.canStartOrdinaryInput(task: input?.target?.taskID) {
                    deviceVoice.beginOrdinaryInput()
                } else {
                    let id = binding.deferAdmission()
                    post(.control(kind, input), admission: id)
                }
                return
            }
            // A release for a rejected press cannot stop a later take. Only
            // a pending contextual admission can still acquire this gesture.
            if !binding.isAwaitingAdmission {
                if kind == .pushToTalkReleased { return }
                if kind == .dismissSelected {
                    post(.control(kind, input, requiresIdle: true))
                    return
                }
            }
        }
        post(.control(kind, input))
    }

    // This is the same FIFO as connection changes and semantic replies.
    // A reset still balances the old press. It cannot grant a new one.
    private func post(_ intent: Intent, admission: UUID? = nil) {
        guard let current else {
            if let admission { binding.finishAdmission(admission) }
            return
        }
        let balancing = resetting
        DispatchQueue.main.async { [weak screen, binding] in
            defer { if let admission { binding.finishAdmission(admission) } }
            guard balancing || binding.grant?.id == current.id else { return }
            screen?.presentInput(intent)
        }
    }
}
