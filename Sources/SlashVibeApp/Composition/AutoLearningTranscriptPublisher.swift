import Foundation
import SlashVibeDomain

/// Wraps the delivery port and hands delivered text to the dictionary: each entry that appears is counted as one use
/// (hot words are ordered by use), and after a successful paste the app watches in the background what the user
/// changes in that field and hands it to the dictionary to learn from (auto-add to dictionary).
/// Delivery itself is unchanged: the result is returned as is, and counting and watching run in the background.
final class AutoLearningTranscriptPublisher: TranscriptPublishPort, @unchecked Sendable {
    private let base: any TranscriptPublishPort
    private let observer: any DictationEditSource
    private let isEnabled: @Sendable () -> Bool
    /// Tutorial practice: `base` reports `.pasted` without delivering, so there is nothing to count or watch.
    private let isDeliverySuppressed: @Sendable () -> Bool
    private let recordUse: @Sendable (String) async -> Void
    private let learn: @Sendable (DictationCorrection) async -> Void
    private let lock = NSLock()
    private var observation: Task<Void, Never>?

    init(base: any TranscriptPublishPort, observer: any DictationEditSource,
         isEnabled: @escaping @Sendable () -> Bool,
         isDeliverySuppressed: @escaping @Sendable () -> Bool,
         recordUse: @escaping @Sendable (String) async -> Void,
         learn: @escaping @Sendable (DictationCorrection) async -> Void) {
        self.base = base
        self.observer = observer
        self.isEnabled = isEnabled
        self.isDeliverySuppressed = isDeliverySuppressed
        self.recordUse = recordUse
        self.learn = learn
    }

    func publish(_ text: String) async -> TranscriptDeliveryOutcome {
        if isDeliverySuppressed() { return await base.publish(text) }
        // End the previous watch before the new delivery pastes: the previous one settles on its last reading before the
        // cancel, and that reading predates this paste.
        lock.withLock { observation?.cancel() }
        let outcome = await base.publish(text)
        guard outcome != .clipboardWriteFailed else { return outcome }
        let recordUse = recordUse
        Task.detached(priority: .utility) { await recordUse(text) }
        guard outcome == .pasted, isEnabled() else { return outcome }
        let observer = observer, learn = learn
        let task = Task.detached(priority: .utility) {
            guard let correction = await observer.observeEdits(afterPasting: text) else { return }
            await learn(correction)
        }
        lock.withLock { observation = task }
        return outcome
    }
}
