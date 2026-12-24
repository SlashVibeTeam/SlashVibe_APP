import Combine
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Screen's Other inline dictation: recording ownership stays with this coordinator, and the Screen coordinator handles only the candidate and the backfill.
@MainActor
public protocol ScreenOtherDictationPort: AnyObject {
    /// Opens one recording round as `.screenOther`. When `.started` is returned the recording is accepted and `completion` is called back at the terminal state;
    /// when `.stoppedPrevious` is returned this press only stopped the old recording and the new candidate is not confirmed; a failed acceptance throws.
    func beginScreenOtherDictation(
        completion: @escaping @MainActor (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> ScreenOtherStart
}

public enum ScreenOtherStart: Sendable, Equatable {
    case started
    case stoppedPrevious
}

/// The Screen holds only recording ownership; context capture, paste and completion status are all handled by the shared dictation flow.
@MainActor
public final class ScreenVoiceInputCoordinator: DisplayVoiceStateSource, ScreenOtherDictationPort {
    private nonisolated let owner = UUID()
    private nonisolated let control: VoiceCaptureControl
    private let capture: VoiceSessionCoordinator
    public nonisolated var activeCaptureID: UUID? {
        guard let active = control.active, active.screenOwner == owner else { return nil }
        return active.id
    }
    nonisolated var isRecordingInput: Bool { control.isRecordingInput }
    private let voiceState: any DisplayVoiceStateSource
    private let focusedInputHandler: @MainActor (PhysicalControlEventKind) -> Void
    private let log: @Sendable (String, LogLevel) -> Void

    public var voiceActivity: DisplayVoiceActivity { voiceState.voiceActivity }
    public var audioLevelWindow: [AudioLevelSample] { voiceState.audioLevelWindow }
    public var voiceActivityPublisher: AnyPublisher<DisplayVoiceActivity, Never> {
        voiceState.voiceActivityPublisher
    }

    public init(
        capture: VoiceSessionCoordinator,
        voiceState: any DisplayVoiceStateSource,
        focusedInputHandler: @escaping @MainActor (PhysicalControlEventKind) -> Void,
        log: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) {
        control = capture.control
        self.capture = capture
        self.voiceState = voiceState
        self.focusedInputHandler = focusedInputHandler
        self.log = log
    }

    /// The Screen can control only the recording reserved by this instance.
    /// A Mac shortcut or another Screen owner can never be stopped by a stale up.
    nonisolated func handleActive(_ kind: PhysicalControlEventKind) -> Bool {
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

    /// A plain device press has no question, handoff or tutorial to validate.
    /// It can reserve and start the microphone without waiting for presentation.
    @VoiceCaptureActor
    func beginOrdinaryInput() {
        let take = VoiceCaptureReservation(source: .screen, delivery: .focusedInput,
                                           screenOwner: owner, completion: nil, tutorial: nil)
        do {
            try control.reserve(take)
            Task { await control.start(take) }
        } catch {
            log("Device voice capture rejected: \(error)", .warning)
        }
    }

    public func handle(_ kind: PhysicalControlEventKind, target: VoiceTarget) {
        if handleActive(kind) { return }
        switch kind {
        case .pushToTalkPressed:
            do {
                try capture.reserve(source: .screen, delivery: .focusedInput, completion: nil, screenOwner: owner)
            } catch {
                log("Device voice capture rejected: \(error)", .warning)
            }
        case .pushToTalkReleased:
            break // A rejected or already ended physical-control recording must not release another source's microphone.
        case .dismissSelected:
            // Cancellation is handled above. An idle click may stop a focused host session,
            // even when no text has just been pasted.
            let pasted = control.consumePendingPaste()
            if target == .unresolvedDetail && !pasted { return }
            focusedInputHandler(kind)
        case .pressPrimary, .pressSecondary:
            let pasted = control.consumePendingPaste()
            guard target == .focusedInput || pasted else { return }
            focusedInputHandler(kind)
        default:
            focusedInputHandler(kind)
        }
    }

    /// A second tap belongs to the existing Other capture, even if its result is already in flight.
    public func repeatActiveCapture() {
        if let id = activeCaptureID { capture.repeatCapturePress(id: id) }
    }

    public func beginScreenOtherDictation(
        completion: @escaping @MainActor (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> ScreenOtherStart {
        if let id = activeCaptureID {
            // A press only stops the old recording and does not confirm the new candidate.
            capture.repeatCapturePress(id: id)
            return .stoppedPrevious
        }
        try capture.reserve(source: .screen, delivery: .screenOther, completion: completion, screenOwner: owner)
        return .started
    }

    nonisolated func clearPendingConfirmation() {
        control.consumePendingPaste()
    }

    public func reset() {
        clearPendingConfirmation()
        interrupt()
    }

    nonisolated func interrupt() {
        if let id = activeCaptureID { control.send(.interrupt, id: id) }
    }
}
