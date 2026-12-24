import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The endpoint store grants input on MainActor. A link loss can revoke that
/// grant before the UI catches up. Only the immutable grant crosses executors.
final class ScreenInputBinding: @unchecked Sendable {
    struct Grant: Sendable {
        let id = UUID()
        let policy: DeviceEndpointPolicy
        let tutorial: Bool
    }

    private let lock = NSLock()
    private var current: Grant?
    private var tutorial = false
    private var blockedTask: UInt64?
    private var pendingAdmission: UUID?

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

    func apply(_ policy: DeviceEndpointPolicy) {
        lock.withLock {
            current = Grant(policy: policy, tutorial: tutorial)
        }
    }

    func setTutorial(_ value: Bool) {
        lock.withLock {
            tutorial = value
            if let current { self.current = Grant(policy: current.policy, tutorial: value) }
        }
    }

    func invalidateGestures(_ grant: Grant) {
        lock.withLock {
            guard current?.id == grant.id else { return }
            current = Grant(policy: grant.policy, tutorial: tutorial)
        }
    }

    func revoke() {
        lock.withLock { current = nil }
    }
}

/// One reader runs mapping, chords and timers in input order. Only admission
/// (handoff, tutorial or inline question), navigation and host actions need the UI.
@VoiceCaptureActor
final class ScreenInputPipeline {
    nonisolated let binding: ScreenInputBinding
    private let deviceVoice: ScreenVoiceInputCoordinator?
    private let keymap: (@Sendable () -> Keymap)?
    private let frontmost: @Sendable () -> String?
    private let clock: any SleepClock
    private let handle: @MainActor @Sendable (PhysicalControlEventKind, ScreenInputEvent?) -> Void
    private let chord: (@MainActor @Sendable (Bool) -> Void)?
    private let undo: @MainActor @Sendable () -> Void
    private let perform: @MainActor @Sendable (KeymapAction) -> Void
    private var current: ScreenInputBinding.Grant?
    private var onDetail = false
    private var mapping = Keymap()
    private var application: String?
    private var resetting = false

    nonisolated init(
        binding: ScreenInputBinding,
        deviceVoice: ScreenVoiceInputCoordinator?,
        keymap: (@Sendable () -> Keymap)?,
        frontmost: @escaping @Sendable () -> String?,
        clock: any SleepClock,
        handle: @escaping @MainActor @Sendable (PhysicalControlEventKind, ScreenInputEvent?) -> Void,
        chord: (@MainActor @Sendable (Bool) -> Void)?,
        undo: @escaping @MainActor @Sendable () -> Void,
        perform: @escaping @MainActor @Sendable (KeymapAction) -> Void
    ) {
        self.binding = binding
        self.deviceVoice = deviceVoice
        self.keymap = keymap
        self.frontmost = frontmost
        self.clock = clock
        self.handle = handle
        self.chord = chord
        self.undo = undo
        self.perform = perform
    }

    private lazy var router: ScreenInputRouter = {
        var chordHandler: (@VoiceCaptureActor (Bool) -> Void)?
        if let chord {
            chordHandler = { [weak self] pressed in self?.post { chord(pressed) } }
        }
        return ScreenInputRouter(contextualHandler: { [weak self] kind, event in
            self?.route(kind, input: event)
        }, newConversationChordHandler: chordHandler, key3DoubleClickHandler: { [weak self] in
            guard let self else { return }
            self.post(self.undo)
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
        case .perform(let action): post { [perform] in perform(action) }
        }
    }

    func receiveConnection(
        _ state: ScreenConnectionState,
        present: @escaping @MainActor @Sendable (ScreenConnectionState) -> Void
    ) async {
        guard let grant = binding.grant, grant.policy.isReady,
              let previous = grant.policy.expectedBindingGeneration else {
            await present(state)
            return
        }
        guard let next = state.bindingGeneration, next >= previous else { return }
        if next == previous, state.phase == .ready, state.deviceInfo != nil {
            // A metadata refresh must leave this reader free to revoke the link.
            DispatchQueue.main.async { [binding] in
                guard binding.grant?.id == grant.id else { return }
                present(state)
            }
            return
        }
        binding.revoke()
        reset(interrupt: true)
        await present(state)
    }

    func receive(_ observation: ScreenInboundObservation,
                 present: @escaping @MainActor @Sendable (ScreenInboundObservation) -> Void) {
        guard let grant = binding.grant,
              ScreenCoordinator.acceptsInboundObservation(observation, policy: grant.policy) else { return }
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
        DispatchQueue.main.async { [binding] in
            defer { if let barrier { binding.finishAdmission(barrier) } }
            guard binding.grant?.policy.expectedBindingGeneration == observation.bindingGeneration else { return }
            present(observation)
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
                    post(completion: { [binding] in binding.finishAdmission(id) }) { [handle] in handle(kind, input) }
                }
                return
            }
            // A release for a rejected press cannot stop a later take. Only
            // a pending contextual admission can still acquire this gesture.
            if !binding.isAwaitingAdmission {
                if kind == .pushToTalkReleased { return }
                if kind == .dismissSelected {
                    post { [handle] in
                        guard deviceVoice.activeCaptureID == nil else { return }
                        handle(kind, input)
                    }
                    return
                }
            }
        }
        post { [handle] in handle(kind, input) }
    }

    private func post(completion: (@Sendable () -> Void)? = nil, _ action: @escaping @MainActor @Sendable () -> Void) {
        guard let current else { return }
        let balancing = resetting
        DispatchQueue.main.async { [binding] in
            defer { completion?() }
            guard balancing || binding.grant?.id == current.id else { return }
            action()
        }
    }
}
