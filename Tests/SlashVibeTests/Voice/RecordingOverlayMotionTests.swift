import Foundation
import Testing
import SlashVibeDomain
@testable import SlashVibeApp

@Suite("RecordingOverlayMotion")
struct RecordingOverlayMotionTests {
    @Test(.bug(id: "voice-meter-clipping", "Loud speech flattened the recording waveform"))
    @MainActor func beamsRespondToChangesAboveTheDeviceMeterLimit() {
        func height(_ rms: Double) -> CGFloat {
            let samples = (0..<5).map {
                AudioLevelSample(rms: rms, peak: 0.8, capturedAt: Date(timeIntervalSince1970: Double($0) / 10))
            }
            return RecordingOverlayMotion.beamLength(index: 4, samples: samples)
        }
        #expect(height(0.2) > height(0.12))
        #expect(height(0.35) > height(0.2))
    }


    @Test @MainActor func outcomesSelectCompletionWithoutHidingPolishFailure() {
        for key in ["voice.outcome.pasted", "voice.outcome.pastedPolishFailed"] {
            #expect(VoiceCapsulePresentation.mode(state: .idle, message: UserFacingMessage(key: key)) == .delivered)
        }
        for key in ["voice.error.internal"] {
            #expect(VoiceCapsulePresentation.mode(state: .idle, message: UserFacingMessage(key: key)) == .notice)
        }
        for key in ["voice.outcome.copied", "voice.outcome.copiedPolishFailed"] {
            #expect(VoiceCapsulePresentation.mode(state: .idle, message: UserFacingMessage(key: key)) == .clipboard)
        }
        #expect(VoiceCapsulePresentation.mode(state: .idle, message: UserFacingMessage(key: "voice.error.clipboardWriteFailed")) == .notice)
        #expect(VoiceCapsulePresentation.mode(state: .finalizing, message: nil) == .processing)
    }

    /// A new capture starts while the completion hint is pending: the pending dismissal is cleared and no longer delays fading.
    @Test @MainActor func startingNewCaptureClearsCompletionDismissal() {
        let model = VoiceCapsulePresentation(), start = Date(timeIntervalSince1970: 100)
        model.update(mode: .processing, samples: [], reduceMotion: false, now: start)
        let completion = start.addingTimeInterval(2)
        model.update(mode: .clipboard, samples: [], reduceMotion: false, now: completion)
        model.update(mode: .capture, samples: [], reduceMotion: false, now: completion.addingTimeInterval(1))
        #expect(model.snapshot.collapseStartedAt == nil)
        #expect(model.successDismissalDelay(now: completion) == 0)
    }

    @Test @MainActor func terminalEmptyProjectionIsADismissalWithoutNoticeContent() {
        #expect(VoiceCapsulePresentation.isDismissal(state: .idle, message: nil))
        #expect(!VoiceCapsulePresentation.isDismissal(state: .idle, message: UserFacingMessage(key: "voice.outcome.pasted")))
        #expect(!VoiceCapsulePresentation.isDismissal(state: .failed, message: UserFacingMessage(key: "voice.error.networkUnavailable")))
        #expect(VoiceCapsulePresentation.notice(state: .idle, message: nil) == .hidden)
        #expect(VoiceCapsulePresentation.notice(state: .recording, message: UserFacingMessage(key: "voice.hint.audioIdle")) == .hidden)
        #expect(VoiceCapsulePresentation.notice(state: .idle, message: UserFacingMessage(key: "voice.outcome.pasted")) == .hidden)
        #expect(VoiceCapsulePresentation.notice(state: .failed, message: nil) == .failure(nil))
        #expect(
            VoiceCapsulePresentation.notice(state: .failed, message: UserFacingMessage(key: "voice.error.networkUnavailable"))
                == .failure(UserFacingMessage(key: "voice.error.networkUnavailable"))
        )
    }

}
