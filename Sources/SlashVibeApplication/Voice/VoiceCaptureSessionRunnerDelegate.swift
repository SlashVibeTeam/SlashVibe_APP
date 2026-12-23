import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

@MainActor
protocol VoiceCaptureSessionRunnerDelegate: AnyObject {
    func captureRunnerDidPublish(_ snapshot: VoiceSessionSnapshot)
    func captureRunnerDidComplete(_ completion: VoiceSessionCompletion)
    /// True only when Records can retrieve a persisted, nonempty recording.
    func captureRunnerDidCompleteFailure(_ completion: VoiceSessionCompletion) async -> Bool
}

extension VoiceCaptureSessionRunnerDelegate {
    func captureRunnerDidCompleteFailure(_ completion: VoiceSessionCompletion) async -> Bool {
        captureRunnerDidComplete(completion)
        return false
    }
}
