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
    private let control: VoiceCaptureControl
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

    /// Freeze the recipient before posting to the UI. Check it before looking
    /// up a paste confirmation, since the latest transcript may belong to a new take.
    func systemKeyValidator() -> @Sendable () -> Bool {
        let target = control.screenKeyTarget
        let process = foregroundPID?()
        return { [control, foregroundPID] in
            if let foregroundPID {
                guard let process, foregroundPID() == process else { return false }
            }
            return control.screenKeyTarget == target
        }
    }

    /// The reader can receive release or cancellation during destination
    /// validation. Whichever arrives last delivers the command to this take.
    final class Press: @unchecked Sendable {
        private let voice: ScreenVoiceInputCoordinator
        private let down: UInt32
        private let mappedMode: PushToTalkMode?
        private let lock = NSLock()
        private var capture: UUID?
        private var pending: VoiceCaptureControl.Command?

        init(voice: ScreenVoiceInputCoordinator, down: UInt32, mappedMode: PushToTalkMode?) {
            self.voice = voice
            self.down = down
            self.mappedMode = mappedMode
        }

        private var admittedID: UUID? { lock.withLock { capture } }

        func admit(after previous: Press? = nil, while isCurrent: () -> Bool, _ start: () -> UUID?) {
            guard isCurrent() else { return }
            // Two queued taps can stop the take started by the first tap.
            // Neither can control a take acquired independently in the meantime.
            if let id = voice.activeCaptureID {
                if previous?.admittedID == id {
                    let cancel = lock.withLock { pending == .cancel }
                    voice.control.send(cancel ? .cancel : .press, id: id)
                }
                return
            }
            guard lock.withLock({ pending == nil || pending == .release }) else { return }
            // A failed admission may overlap an unrelated take on this same Screen.
            // Only the reservation returned to this press may receive its commands.
            guard let id = start() else { return }
            // The reader may have revoked the source during destination validation.
            guard isCurrent() else {
                voice.control.send(.interrupt, id: id)
                return
            }
            let earlyCommand = lock.withLock {
                capture = id
                return pending
            }
            if let earlyCommand { voice.control.send(earlyCommand, id: id) }
        }

        func cancel() { finish(.cancel) }

        func release(at sample: UInt32) {
            let mode = mappedMode ?? .measured(down: down, up: sample)
            // A hold can predate the capture timer. Never latch that release as a tap.
            finish(mode == .hold ? .end : .release)
        }

        private func finish(_ command: VoiceCaptureControl.Command) {
            let id = lock.withLock { () -> UUID? in
                guard pending != .cancel else { return nil }
                pending = command
                return capture
            }
            if let id { voice.control.send(command, id: id) }
        }
    }

    /// The Screen can control only the recording reserved by this instance.
    /// A Mac shortcut or another Screen owner can never be stopped by a stale up.
    func handleActive(_ kind: PhysicalControlEventKind) -> Bool {
        guard let id = activeCaptureID else { return false }
        switch kind {
        case .pushToTalkPressed: control.send(.press, id: id)
        case .pushToTalkReleased: control.send(.release, id: id)
        case .dismissSelected: control.send(.cancel, id: id)
        case .pressPrimary, .pressSecondary: break
        default: break
        }
        return true
    }

    @discardableResult
    func beginOrdinaryInput(isolation: isolated (any Actor)? = #isolation) -> UUID? {
        do {
            return try control.begin(source: .screen, delivery: .focusedInput, screenOwner: owner, isolation: isolation)
        } catch {
            log("Device voice capture rejected: \(error)", .warning)
            return nil
        }
    }

    /// Return only the action that the host must perform against its current focus.
    /// Consume paste confirmation on the same turn, before a new recording can replace it.
    public func handle(
        _ kind: PhysicalControlEventKind, target: VoiceTarget, isolation: isolated (any Actor)? = #isolation
    ) -> PhysicalControlEvent? {
        if handleActive(kind) { return nil }
        switch kind {
        case .pushToTalkPressed:
            beginOrdinaryInput(isolation: isolation)
            return nil
        case .pushToTalkReleased:
            return nil
        case .dismissSelected:
            let pasted = control.consumePendingPaste()
            if target == .unresolvedDetail && !pasted { return nil }
        case .pressPrimary, .pressSecondary:
            let pasted = control.consumePendingPaste()
            guard target == .focusedInput || pasted else { return nil }
        default:
            break
        }
        return PhysicalControlEvent(source: .screen, kind: kind)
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
