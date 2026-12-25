import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Screen's Other inline dictation: recording ownership stays with this coordinator, and the Screen coordinator handles only the candidate and the backfill.
public protocol ScreenOtherDictationPort: AnyObject, Sendable {
    /// Opens one recording round as `.screenOther`. When `.started` is returned the recording is accepted and `completion` is called back at the terminal state;
    /// when `.stoppedPrevious` is returned this press only stopped the old recording and the new candidate is not confirmed; a failed acceptance throws.
    func beginScreenOtherDictation(
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> ScreenOtherStart
}

public enum ScreenOtherStart: Sendable, Equatable {
    case started
    case stoppedPrevious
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
    private let log: @Sendable (String, LogLevel) -> Void

    public var voiceActivity: DisplayVoiceActivity { voiceState.voiceActivity }
    public var displayAudioLevels: [AudioLevelSample] { voiceState.displayAudioLevels }
    public func makeVoiceActivityStream() -> AsyncStream<DisplayVoiceUpdate> {
        voiceState.makeVoiceActivityStream()
    }

    public init(
        capture: VoiceSessionCoordinator,
        voiceState: any DisplayVoiceStateSource,
        log: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) {
        control = capture.control
        self.voiceState = voiceState
        self.log = log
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

    func beginOrdinaryInput(isolation: isolated (any Actor)? = #isolation) {
        do {
            _ = try control.begin(source: .screen, delivery: .focusedInput, screenOwner: owner, isolation: isolation)
        } catch {
            log("Device voice capture rejected: \(error)", .warning)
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

    /// A second tap belongs to the existing Other capture, even if its result is already in flight.
    public func repeatActiveCapture() {
        if let id = activeCaptureID { control.send(.press, id: id) }
    }

    public func beginScreenOtherDictation(
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> ScreenOtherStart {
        if let id = activeCaptureID {
            // A press only stops the old recording and does not confirm the new candidate.
            control.send(.press, id: id)
            return .stoppedPrevious
        }
        _ = try control.begin(source: .screen, delivery: .screenOther, screenOwner: owner, completion: completion)
        return .started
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
