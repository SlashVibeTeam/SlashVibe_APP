import Foundation

/// Each subscriber has an independent buffer. Registration and optional replay share one lock.
/// The owner serializes writes through the end of yield, since delivery happens outside the lock.
final class AsyncStreamFanout<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let retainsLatest: Bool
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]
    private var latest: Element?

    init(retainsLatest: Bool = false) {
        self.retainsLatest = retainsLatest
    }

    /// Synchronous readers see the same committed value a new subscription would replay.
    var retainedValue: Element? { lock.withLock { latest } }

    deinit {
        for subscriber in continuations.values { subscriber.finish() }
    }

    func subscribe(
        _ policy: AsyncStream<Element>.Continuation.BufferingPolicy
    ) -> AsyncStream<Element> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: policy) { continuation in
            lock.withLock {
                continuations[id] = continuation
                if retainsLatest, let latest { continuation.yield(latest) }
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                _ = self.lock.withLock { self.continuations.removeValue(forKey: id) }
            }
        }
    }

    func yield(_ element: Element) {
        let targets = lock.withLock { () -> [AsyncStream<Element>.Continuation] in
            if retainsLatest { latest = element }
            return Array(continuations.values)
        }
        for continuation in targets {
            continuation.yield(element)
        }
    }
}
