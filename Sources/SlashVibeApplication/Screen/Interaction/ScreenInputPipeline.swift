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

    private lazy var router = ScreenInputRouter(clock: clock, supportsChord: supportsChord) { [weak self] command in
        self?.route(command)
    }

    private func context(for grant: ScreenInputBinding.Grant) -> ScreenInputRouter.Context {
        guard !grant.tutorial, let keymap else { return .init() }
        let mapping = keymap()
        let app = mapping.bindings.contains { $0.app != nil } ? frontmost() : nil
        return .init(keymap: mapping, app: app, screenOwnsCoreActions: onDetail)
    }

    private func target(for grant: ScreenInputBinding.Grant, needsProcess: Bool) -> ScreenInputCommand.Target {
        guard let deviceVoice else {
            return .init(grantID: grant.id, voice: .idle(after: nil), process: nil)
        }
        let pending = binding.isAwaitingAdmission ? voicePress : nil
        return deviceVoice.keyTarget(grantID: grant.id, pending: pending, needsProcess: needsProcess && !grant.tutorial)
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
            router.handle(input, context: context(for: grant), recording: deviceVoice?.isRecordingInput == true) {
                target(for: grant, needsProcess: $0)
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
        router.reset()
        resetting = false
        current = nil
        if !preserveNavigation { onDetail = false }
    }

    private func route(_ command: ScreenInputCommand) {
        let target = command.target
        guard let current, current.id == target.grantID,
              resetting || (!Task.isCancelled && binding.grant?.id == target.grantID) else { return }
        let voice = deviceVoice
        switch command.action {
        case .release(let down, let up):
            if voice == nil {
                post(.control(.pushToTalkReleased, up), to: target)
            } else if !resetting, let up, voicePress?.down == down {
                voicePress?.release(at: up.sampleMilliseconds)
                if !binding.isAwaitingAdmission { voicePress = nil }
            }
        case .speak(let input, let mode):
            if let voice {
                switch target.voice {
                case .recording(let id):
                    _ = voice.handleActive(.pushToTalkPressed, id: id)
                    return
                case .pending(let press):
                    guard voicePress === press else { return }
                    if let id = press.admittedID {
                        _ = voice.handleActive(.pushToTalkPressed, id: id)
                        return
                    }
                case .idle:
                    guard !binding.isAwaitingAdmission, voice.currentVoice == target.voice else { return }
                }
                admit(input, mode: mode, deviceVoice: voice, current: current)
            } else if input.otherCandidate != nil, !current.tutorial, let screen {
                Task { await screen.admitOther(input, grant: current) }
            } else {
                post(.control(.pushToTalkPressed, input), to: target)
            }
        case .cancel(let input): routeKey(.dismissSelected, input: input, target: target, voice: voice)
        case .confirm(let input): routeKey(.pressSecondary, input: input, target: target, voice: voice)
        case .chord(let pressed): post(.chord(pressed), to: target)
        case .undo: post(.undo, to: target)
        case .perform(.builtin(let builtin)): post(.builtin(builtin), to: target)
        case .perform(.steps(let steps)):
            guard let stepRunner else {
                log("Cannot run mapped steps without a keymap runner", .warning)
                return
            }
            guard voice?.matches(target) != false, !binding.isAwaitingAdmission else { return }
            binding.submit(steps, to: stepRunner, for: current)
        }
    }

    private func routeKey(_ kind: PhysicalControlEventKind, input: ScreenInputEvent,
                          target: ScreenInputCommand.Target, voice: ScreenVoiceInputCoordinator?) {
        switch target.voice {
        case .pending(let press):
            // A decision may arrive before or after this exact press was admitted.
            if kind == .dismissSelected { press.cancel() }
            return
        case .recording(let id):
            if voice?.handleActive(kind, id: id) == true { return }
        case .idle: break
        }
        post(.control(kind, input, requiresIdle: voice != nil), to: target)
    }

    private func admit(_ input: ScreenInputEvent, mode: PushToTalkMode?,
                       deviceVoice: ScreenVoiceInputCoordinator, current: ScreenInputBinding.Grant) {
        let previous = voicePress
        let press = ScreenVoiceInputCoordinator.Press(
            voice: deviceVoice, down: input, mappedMode: mode)
        voicePress = press
        if let admission = binding.deferVoiceStart(input) {
            if current.tutorial {
                enqueue(on: screen) { [binding] screen in
                    defer { binding.finishAdmission(admission.id) }
                    screen.practice.admitVoice(press, after: previous, grant: current, device: deviceVoice)
                }
                return
            }
            // A following press can stop an Other answer even after
            // leaving its page. Keep both destinations in input order.
            voiceAdmission = Task { [voiceAdmission, binding, log, weak screen] in
                defer { binding.finishAdmission(admission.id) }
                await voiceAdmission?.value
                guard !Task.isCancelled, binding.grant?.id == current.id else { return }
                if input.otherCandidate != nil {
                    await screen?.admitOther(input, grant: current, press: press, previous: previous)
                } else {
                    press.admitFocusedInput(after: previous, while: { binding.grant?.id == current.id }) {
                        guard !admission.blocked, !binding.handoff.shouldBlockVoiceStart(
                            taskID: input.target?.taskID, activity: deviceVoice.voiceActivity
                        ) else {
                            log("Device voice capture rejected: host session is not ready", .warning)
                            return false
                        }
                        return true
                    }
                }
            }
        } else {
            press.admitFocusedInput(while: { binding.grant?.id == current.id })
        }
    }

    // Only host effects depend on foreground focus. A recording cancellation
    // already went directly to the press or capture identified by the down edge.
    private func post(_ intent: Intent, to target: ScreenInputCommand.Target) {
        let balancing = resetting
        let validate: ScreenVoiceInputCoordinator?
        switch intent {
        case .undo, .builtin, .control(.pressPrimary, _, _), .control(.pressSecondary, _, _), .control(.dismissSelected, _, _):
            validate = current?.tutorial == true ? nil : deviceVoice
        default: validate = nil
        }
        enqueue(on: screen) { [binding, log] screen in
            guard balancing || binding.grant?.id == target.grantID else { return }
            if let validate, binding.isAwaitingAdmission || !validate.matches(target) {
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
