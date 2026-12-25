import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Screen's Other inline dictation: recording ownership stays with this coordinator, and the Screen coordinator handles only the candidate and the backfill.
public protocol ScreenOtherDictationPort: AnyObject, Sendable {
    /// Only a started round returns its recording ID and receives a terminal callback.
    /// Stopping a previous recording leaves the candidate unconfirmed.
    func beginScreenOtherDictation(
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> ScreenOtherStart
}

public enum ScreenOtherStart: Sendable, Equatable {
    case started(UUID)
    case stoppedPrevious
}

extension PushToTalkMode {
    static let decisionWindow: Duration = .milliseconds(400)

    static func measured(down: UInt32, up: UInt32) -> Self {
        Duration.milliseconds(up &- down) >= decisionWindow ? .hold : .tap
    }
}

/// The Screen holds only recording ownership; context capture, paste and completion status are all handled by the shared dictation flow.
public final class ScreenVoiceInputCoordinator: DisplayVoiceStateSource, ScreenOtherDictationPort {
    private let owner = UUID()
    let control: VoiceCaptureControl
    public var activeCaptureID: UUID? {
        guard let active = control.active, active.screenOwner == owner else { return nil }
        return active.id
    }
    var isRecordingInput: Bool { control.isRecordingInput }
    private let voiceState: any DisplayVoiceStateSource
    private let foregroundPID: (@Sendable () -> pid_t?)?
    private let log: @Sendable (String, LogLevel) -> Void

    public var voiceActivity: DisplayVoiceActivity { voiceState.voiceActivity }
    public var displayAudioLevels: [AudioLevelSample] { voiceState.displayAudioLevels }
    public func makeVoiceActivityStream() -> AsyncStream<DisplayVoiceUpdate> {
        voiceState.makeVoiceActivityStream()
    }

    public init(
        capture: VoiceSessionCoordinator,
        voiceState: any DisplayVoiceStateSource,
        foregroundPID: (@Sendable () -> pid_t?)? = nil,
        log: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) {
        control = capture.control
        self.voiceState = voiceState
        self.foregroundPID = foregroundPID
        self.log = log
    }

    func keyTarget(grantID: UUID, pending: Press?, needsProcess: Bool) -> ScreenInputCommand.Target {
        var voice = control.screenKeyTarget
        if case .idle = voice, let pending { voice = .pending(pending) }
        return .init(grantID: grantID, voice: voice, process: needsProcess ? foregroundPID?() : nil)
    }

    func matches(_ target: ScreenInputCommand.Target) -> Bool {
        if let foregroundPID {
            guard let process = target.process, foregroundPID() == process else { return false }
        }
        return control.screenKeyTarget == target.voice
    }

    var currentVoice: ScreenInputCommand.Voice { control.screenKeyTarget }

    /// A release either joins the reservation or goes directly to the bound ID.
    /// Lock order is press then control. Validation, logging and startup stay outside both.
    final class Press: @unchecked Sendable, Equatable {
        static func == (lhs: Press, rhs: Press) -> Bool { lhs === rhs }

        private let voice: ScreenVoiceInputCoordinator
        let down: ScreenInputEvent
        private let mappedMode: PushToTalkMode?
        private let lock = NSLock()
        private var capture: UUID?
        private var pending: VoiceCaptureControl.Command?

        init(voice: ScreenVoiceInputCoordinator, down: ScreenInputEvent, mappedMode: PushToTalkMode?) {
            self.voice = voice
            self.down = down
            self.mappedMode = mappedMode
        }

        var admittedID: UUID? { lock.withLock { capture } }

        private var canStartLocked: Bool { pending == nil || pending == .tap }

        fileprivate func bind(_ reserve: (VoiceCaptureControl.Command?) throws -> UUID) rethrows -> UUID? {
            try lock.withLock {
                guard canStartLocked else { return nil }
                let id = try reserve(pending)
                capture = id
                return id
            }
        }

        @VoiceCaptureActor
        func admitFocusedInput(
            after previous: Press? = nil, while isCurrent: () -> Bool, allowed: () -> Bool = { true }
        ) {
            let id = admit(after: previous, while: isCurrent) {
                guard allowed() else { return nil }
                return voice.reserveInput(delivery: .focusedInput, press: self)
            }
            if let id { Task { [voice] in await voice.control.start(id: id) } }
        }

        func admit(after previous: Press? = nil, while isCurrent: () -> Bool, _ acquire: () -> UUID?) -> UUID? {
            guard isCurrent() else { return nil }
            // Two queued taps can stop the take started by the first tap.
            // Neither can control a take acquired independently in the meantime.
            if let id = voice.activeCaptureID {
                if previous?.admittedID == id {
                    let cancel = lock.withLock { pending == .cancel }
                    voice.control.send(cancel ? .cancel : .press, id: id, fromDevice: true)
                }
                return nil
            }
            guard lock.withLock({ canStartLocked }) else { return nil }
            // A failed admission may overlap an unrelated take on this same Screen.
            // Only the reservation returned to this press may receive its commands.
            guard let id = acquire() else { return nil }
            // The reader may have revoked the source during destination validation.
            guard isCurrent() else {
                voice.control.send(.interrupt, id: id)
                return nil
            }
            return id
        }

        /// Other starts independently and only hands back the accepted ID.
        func admitOther(after previous: Press?, while isCurrent: () -> Bool, _ start: () -> UUID?) {
            guard let id = admit(after: previous, while: isCurrent, start) else { return }
            let earlyCommand = lock.withLock {
                capture = id
                return pending
            }
            if let earlyCommand { voice.control.send(earlyCommand, id: id) }
        }

        func cancel() { finish(.cancel) }

        func release(at sample: UInt32) {
            let mode = mappedMode ?? .measured(down: down.sampleMilliseconds, up: sample)
            // A hold can predate the capture timer. Never latch that release as a tap.
            finish(mode == .hold ? .hold : .tap)
        }

        private func finish(_ command: VoiceCaptureControl.Command) {
            let id = lock.withLock { () -> UUID? in
                guard pending != .cancel else { return nil }
                pending = command
                return capture
            }
            if let id { voice.control.send(command, id: id, fromDevice: true) }
        }
    }

    /// The Screen can control only the recording reserved by this instance.
    /// A Mac shortcut or another Screen owner can never be stopped by a stale up.
    func handleActive(_ kind: PhysicalControlEventKind, id: UUID) -> Bool {
        guard activeCaptureID == id else { return false }
        switch kind {
        case .pushToTalkPressed: control.send(.press, id: id)
        case .pushToTalkReleased: control.send(.release, id: id)
        case .dismissSelected: control.send(.cancel, id: id, fromDevice: true)
        case .pressPrimary, .pressSecondary: break
        default: break
        }
        return true
    }

    /// Consume paste confirmation on this turn, before another recording can replace it.
    func hostEvent(_ kind: PhysicalControlEventKind, target: VoiceTarget) -> PhysicalControlEvent? {
        if let id = activeCaptureID, handleActive(kind, id: id) { return nil }
        switch kind {
        case .pushToTalkReleased: return nil
        case .dismissSelected:
            let pasted = control.consumePendingPaste()
            if target == .unresolvedDetail && !pasted { return nil }
        case .pressPrimary, .pressSecondary:
            let pasted = control.consumePendingPaste()
            guard target == .focusedInput || pasted else { return nil }
        default: break
        }
        return .init(source: .screen, kind: kind)
    }

    func reserveInput(
        delivery: VoiceCaptureDelivery, press: Press? = nil,
        tutorial: VoiceCaptureReservation.TutorialCompletion? = nil
    ) -> UUID? {
        func reserve(_ earlyCommand: VoiceCaptureControl.Command?) throws -> UUID {
            try control.reserve(source: .screen, delivery: delivery, screenOwner: owner,
                                earlyCommand: earlyCommand, tutorial: tutorial)
        }
        do {
            if let press { return try press.bind(reserve) }
            return try reserve(nil)
        } catch {
            log("Device voice capture rejected: \(error)", .warning)
            return nil
        }
    }

    public func beginScreenOtherDictation(
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> ScreenOtherStart {
        if let id = activeCaptureID {
            // A press only stops the old recording and does not confirm the new candidate.
            control.send(.press, id: id)
            return .stoppedPrevious
        }
        let id = try control.begin(source: .screen, delivery: .screenOther, screenOwner: owner, completion: completion)
        return .started(id)
    }

    func clearPendingConfirmation() {
        control.consumePendingPaste()
    }

    public func reset() {
        clearPendingConfirmation()
        interrupt()
    }

    func interrupt() {
        if let id = activeCaptureID { control.send(.interrupt, id: id) }
    }
}
