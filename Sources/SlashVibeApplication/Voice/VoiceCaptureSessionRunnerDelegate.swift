import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

protocol VoiceCaptureSessionRunnerDelegate: AnyObject, Sendable {
    @VoiceCaptureActor func captureRunnerDidStartRecognition(_ task: Task<Void, Never>)
    @VoiceCaptureActor func captureRunnerDidPublish(_ snapshot: VoiceSessionSnapshot)
    @VoiceCaptureActor func captureRunnerDidComplete(_ completion: VoiceSessionCompletion)
    /// True only when Records can retrieve a persisted, nonempty recording.
    @VoiceCaptureActor func captureRunnerDidCompleteFailure(_ completion: VoiceSessionCompletion) async -> Bool
}

extension VoiceCaptureSessionRunnerDelegate {
    @VoiceCaptureActor func captureRunnerDidStartRecognition(_ task: Task<Void, Never>) {}

    @VoiceCaptureActor func captureRunnerDidCompleteFailure(_ completion: VoiceSessionCompletion) async -> Bool {
        captureRunnerDidComplete(completion)
        return false
    }
}
