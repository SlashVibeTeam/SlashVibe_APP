import Foundation
import SlashVibeDomain

/// One practice take starts with a physical press. Only a matching release
/// can classify a hold, and only a second press after release completes a tap.
struct TutorialVoiceCapture {
    enum Outcome {
        case draft(VoiceTranscriptResult, DeviceTutorialCoordinator.VoiceExercise)
        case cancelled, failed, dismissed
    }

    private enum Phase { case pressed, released, tap, hold }
    private let first: PhysicalControlEvent
    private var phase = Phase.pressed
    var cancelRequested = false

    init(_ press: PhysicalControlEvent) { first = press }

    mutating func pressAgain(_ press: PhysicalControlEvent) {
        if press.source == first.source, phase != .pressed { phase = .tap }
    }

    mutating func release(_ release: PhysicalControlEvent) -> Bool {
        guard release.source == first.source else { return false }
        if phase == .pressed {
            phase = release.occurredAt.timeIntervalSince(first.occurredAt) >= 0.4 ? .hold : .released
        }
        return true
    }

    /// A late completion for the previous take cannot retire this capture.
    func outcome(_ completion: VoiceSessionCompletion) -> Outcome? {
        guard completion.startedAt >= first.occurredAt.addingTimeInterval(-0.1) else { return nil }
        if cancelRequested { return completion.kind == .cancelled ? .cancelled : .failed }
        if completion.kind == .cancelled { return .dismissed }
        guard let result = completion.result,
              (completion.recordingDuration ?? completion.sessionDuration) >= 0.5,
              !result.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !result.polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failed }
        switch phase {
        case .tap: return .draft(result, .tap)
        case .hold: return .draft(result, .hold)
        case .pressed, .released: return .failed
        }
    }
}
