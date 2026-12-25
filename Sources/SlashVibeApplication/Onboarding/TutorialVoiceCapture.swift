import Foundation
import SlashVibeDomain

/// Practice evidence follows the commands accepted by this reservation.
enum TutorialVoiceCapture: Sendable {
    case pressed, released, tap, hold, cancelled

    enum Outcome {
        case draft(VoiceTranscriptResult, DeviceTutorialCoordinator.VoiceExercise)
        case cancelled, failed, dismissed
    }

    mutating func apply(_ command: VoiceCaptureControl.Command, deviceRecording: Bool) {
        switch command {
        case .tap where self == .pressed: self = .released
        case .hold where self == .pressed: self = .hold
        case .press where self == .released: self = .tap
        case .cancel where deviceRecording: self = .cancelled
        default: break
        }
    }

    func outcome(_ completion: VoiceSessionCompletion) -> Outcome {
        if self == .cancelled { return completion.kind == .cancelled ? .cancelled : .failed }
        if completion.kind == .cancelled { return .dismissed }
        guard case .tutorialPreview(let result) = completion.kind,
              !result.polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failed }
        switch self {
        case .tap: return .draft(result, .tap)
        case .hold: return .draft(result, .hold)
        default: return .failed
        }
    }
}
