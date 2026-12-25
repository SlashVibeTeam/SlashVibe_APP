import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// One reader runs mapping, chords and timers in input order. Only admission
/// for contextual Mac keys and tutorial gestures needs the UI.
@VoiceCaptureActor
final class ScreenInputPipeline {
    nonisolated let binding: ScreenInputBinding
    private let host: ScreenHostSession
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
    private var voiceAdmission: Task<Void, Never>?
    private var voicePress: ScreenVoiceInputCoordinator.Press?

    nonisolated init(
        host: ScreenHostSession,
        deviceVoice: ScreenVoiceInputCoordinator?,
        txBatteryHandler: @escaping @Sendable (USBTXBattery, EndpointBindingGeneration) -> Void,
        keymap: (@Sendable () -> Keymap)?,
        frontmost: @escaping @Sendable () -> String?,
        clock: any SleepClock,
        supportsChord: Bool,
        stepRunner: KeymapStepRunner?,
        log: @escaping @Sendable (String, LogLevel) -> Void
    ) {
        self.host = host
        self.binding = host.binding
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
        return ScreenInputRouter(contextualHandler: { [weak self] kind, event, mode in
            self?.route(kind, input: event, mode: mode)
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
        case .dispatch(let kind, let input, let mode): router.dispatch(kind, input: input, mode: mode)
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
        _ state: ScreenConnectionState, store: DeviceEndpointStore, afterSequence: UInt64,
        screen: ScreenCoordinator
    ) async {
        guard let change = binding.commit(state, to: store, afterSequence: afterSequence) else { return }
        if change.replacingGrant {
            reset(interrupt: true)
            deviceVoice?.clearPendingConfirmation()
        }
        guard let grant = binding.grant else { return }
        await screen.receiveConnection(change, grant: grant)
        if change.replacingGrant { await host.synchronizeConnection(grant) }
    }

    func receive(_ observation: ScreenInboundObservation, screen: ScreenCoordinator,
                 requests: ScreenDisplayRequests) async {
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
        // Process host edges in reader order. Long-running effects only report
        // their result back to the session. Tutorial actions stay local.
        switch observation.event {
        case .hostScroll where !grant.tutorial:
            await host.consume(observation, grant: grant, requests: requests)
            return
        case .semanticInteraction(let action) where !grant.tutorial &&
                (action.kind == .openHostSession || action.kind == .returnHostSession):
            await host.consume(observation, grant: grant, requests: requests)
            return
        case .navigationState where !grant.tutorial:
            await host.consume(observation, grant: grant, requests: requests)
        default: break
        }
        guard !Task.isCancelled, binding.grant?.connectionID == grant.connectionID else { return }
        if grant.tutorial {
            enqueue(on: screen) { [binding] screen in
                guard binding.grant?.connectionID == grant.connectionID,
                      binding.grant?.tutorial == true else { return }
                screen.practice.receive(observation)
            }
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
            binding.noteDeviceInput()
            return
        case .joystickDirection:
            binding.noteDeviceInput()
            return
        case .navigationState(let state): onDetail = state.page == .detail
        case .inputStateInvalidated:
            binding.invalidateGestures(grant)
            deviceVoice?.clearPendingConfirmation()
            reset(interrupt: true, preserveNavigation: true)
            current = binding.grant
            await host.consume(observation, grant: grant, requests: requests)
        default: break
        }
        // Release, source loss and host control above never wait for rendering,
        // a reply or AppKit. Only the short business decision is ordered here.
        await screen.receive(observation, grant: grant)
    }

    func reset(interrupt: Bool, preserveNavigation: Bool = false) {
        if interrupt { deviceVoice?.interrupt() }
        voiceAdmission?.cancel()
        voiceAdmission = nil
        voicePress = nil
        resetting = true
        gate.reset()
        router.reset()
        resetting = false
        current = nil
        if !preserveNavigation { onDetail = false }
    }

    private func route(_ kind: PhysicalControlEventKind, input: ScreenInputEvent?, mode: PushToTalkMode?) {
        // Balancing a legacy button callback on reset may never authorize a
        // physical microphone release. Device loss is an interruption.
        if resetting, deviceVoice != nil { return }
        guard resetting || binding.grant?.id == current?.id else { return }
        if let deviceVoice, let current, !current.tutorial {
            if kind == .pushToTalkReleased {
                if let input { voicePress?.release(at: input.sampleMilliseconds) }
                // KEY3 or a second tap can already be queued behind this press.
                if !binding.isAwaitingAdmission { voicePress = nil }
                return
            }
            let pending = binding.isAwaitingAdmission ? voicePress : nil
            if deviceVoice.handleActive(kind) { return }
            if let pending, kind == .pressSecondary || kind == .dismissSelected {
                // KEY2 and KEY3 belong to this press even before it reserves the microphone.
                if kind == .dismissSelected { pending.cancel() }
                return
            }
            if kind == .pushToTalkPressed, let input {
                let previous = voicePress
                let press = ScreenVoiceInputCoordinator.Press(
                    voice: deviceVoice, down: input.sampleMilliseconds, mappedMode: mode)
                voicePress = press
                if let admission = binding.deferVoiceStart(input) {
                    // A following press can stop an Other answer even after
                    // leaving its page. Keep both destinations in input order.
                    voiceAdmission = Task { [voiceAdmission, binding, log, weak screen] in
                        defer { binding.finishAdmission(admission.id) }
                        await voiceAdmission?.value
                        guard !Task.isCancelled, binding.grant?.id == current.id else { return }
                        if input.otherCandidate != nil {
                            await screen?.admitOther(input, grant: current, press: press, previous: previous)
                        } else {
                            press.admit(after: previous, while: { binding.grant?.id == current.id }) {
                                guard !admission.blocked, !binding.handoff.shouldBlockVoiceStart(
                                    taskID: input.target?.taskID, activity: deviceVoice.voiceActivity
                                ) else {
                                    log("Device voice capture rejected: host session is not ready", .warning)
                                    return nil
                                }
                                return deviceVoice.beginOrdinaryInput()
                            }
                        }
                    }
                } else {
                    press.admit(while: { binding.grant?.id == current.id }) { deviceVoice.beginOrdinaryInput() }
                }
                return
            }
            if kind == .dismissSelected {
                post(.control(kind, input, requiresIdle: true))
                return
            }
        }
        if kind == .pushToTalkPressed, let input, input.otherCandidate != nil,
           let current, !current.tutorial, let screen {
            Task { await screen.admitOther(input, grant: current) }
            return
        }
        post(.control(kind, input))
    }

    // A reset still balances the old press. It cannot grant a new one.
    private func post(_ intent: Intent) {
        guard let current else { return }
        let balancing = resetting
        let validate: (@Sendable () -> Bool)?
        switch intent {
        case .undo, .control(.pressPrimary, _, _), .control(.pressSecondary, _, _), .control(.dismissSelected, _, _):
            validate = current.tutorial ? nil : deviceVoice?.systemKeyValidator()
        default: validate = nil
        }
        enqueue(on: screen) { [binding, log] screen in
            guard balancing || binding.grant?.id == current.id else { return }
            if let validate, !validate() {
                log("Discarded queued Screen key because its app or recording changed", .debug)
                return
            }
            screen.presentInput(intent)
        }
    }

    // Practice and contextual Mac input retain their FIFO. A busy UI delays
    // these effects, never live questions or an active recording's release.
    nonisolated func enqueue(
        on screen: ScreenCoordinator?,
        _ present: @escaping @MainActor @Sendable (ScreenCoordinator) -> Void
    ) {
        DispatchQueue.main.async { [weak screen] in
            if let screen { present(screen) }
        }
    }
}
