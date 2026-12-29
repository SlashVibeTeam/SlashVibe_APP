import Foundation
import os
import SlashVibeDomain
import Testing
@testable import SlashVibeApp

/// A watch settles before the next delivery pastes: `docs/modules/VoiceInput/dictionary-auto-learn.md`, "Watching".
@Suite
struct AutoLearningTranscriptPublisherTests {
    @Test(.bug(id: "auto-learn-quick-next-dictation", "Correcting and then dictating the next sentence right away dropped the whole correction"))
    func previousObservationSettlesBeforeNextPasteAndStillLearns() async throws {
        let log = Log()
        let publisher = AutoLearningTranscriptPublisher(
            base: RecordingPublisher(log: log), observer: SettlingObserver(log: log),
            isEnabled: { true },
            isDeliverySuppressed: { false },
            recordUse: { text in log.append("use:\(text)") },
            learn: { correction in log.append("learn:\(correction.corrected)") }
        )
        _ = await publisher.publish("first")
        #expect(await eventuallyHolds { log.events.contains("observe:first") })
        _ = await publisher.publish("second")
        #expect(await eventuallyHolds { log.events.contains("learn:first fixed") && log.events.contains("use:second") })

        let events = log.events
        let cancelled = try #require(events.firstIndex(of: "cancelled:first"))
        let secondPaste = try #require(events.firstIndex(of: "paste:second"))
        #expect(cancelled < secondPaste)
        #expect(events.contains("use:first"))
    }

    @Test func clipboardFallbackCountsUseButDoesNotObserve() async throws {
        let log = Log()
        let publisher = AutoLearningTranscriptPublisher(
            base: RecordingPublisher(log: log, outcome: .copiedToClipboard), observer: SettlingObserver(log: log),
            isEnabled: { true },
            isDeliverySuppressed: { false },
            recordUse: { text in log.append("use:\(text)") },
            learn: { _ in log.append("learn") }
        )
        _ = await publisher.publish("only")
        #expect(await eventuallyHolds { log.events.contains("use:only") })
        #expect(!log.events.contains("observe:only"))
    }

    @Test(.bug(id: "auto-learn-onboarding-practice", "Practice sentences spoken during onboarding counted as dictionary uses"))
    func practiceTextThatIsNotDeliveredIsNeitherCountedNorWatched() async throws {
        let log = Log()
        let practicing = OSAllocatedUnfairLock(initialState: true)
        let publisher = AutoLearningTranscriptPublisher(
            base: RecordingPublisher(log: log), observer: SettlingObserver(log: log),
            isEnabled: { true },
            isDeliverySuppressed: { practicing.withLock { $0 } },
            recordUse: { text in log.append("use:\(text)") },
            learn: { _ in log.append("learn") }
        )
        #expect(await publisher.publish("practice") == .pasted)
        practicing.withLock { $0 = false }
        _ = await publisher.publish("real")
        #expect(await eventuallyHolds { log.events.contains("use:real") && log.events.contains("observe:real") })
        #expect(!log.events.contains("use:practice") && !log.events.contains("observe:practice"))
    }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var events: [String] { lock.withLock { storage } }
    func append(_ event: String) { lock.withLock { storage.append(event) } }
}

private struct RecordingPublisher: TranscriptPublishPort {
    let log: Log
    var outcome: TranscriptDeliveryOutcome = .pasted
    func publish(_ text: String) async -> TranscriptDeliveryOutcome {
        log.append("paste:\(text)")
        return outcome
    }
}

/// Watches until cancelled, then settles on the last reading; the cancel callback runs synchronously with `cancel()`,
/// so the recorded order is the order the cancels happened in.
private struct SettlingObserver: DictationEditSource {
    let log: Log
    func observeEdits(afterPasting pastedText: String) async -> DictationCorrection? {
        await withTaskCancellationHandler {
            // Logged inside the handler so the test only moves on once a cancel is recorded at the moment it happens.
            log.append("observe:\(pastedText)")
            // Suspends until the next delivery cancels this watch; the sleep ends early on cancellation.
            try? await Task.sleep(for: .seconds(3600))
        } onCancel: {
            log.append("cancelled:\(pastedText)")
        }
        return DictationCorrection(original: pastedText, corrected: "\(pastedText) fixed")
    }
}
