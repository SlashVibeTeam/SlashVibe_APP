import Foundation

/// Single-subscription-surface fan-out: each port takes its own stream, so multiple subscribers of the same underlying data do not starve one another.
/// The backpressure policy is expressed by the subscriber-side bufferingPolicy (latest-wins streams use bufferingNewest(1)).
/// The hub lifecycle spans helper restarts: when host supervision restarts the helper with backoff the streams do not break,
/// and only an explicit shutdown terminates them (device-runtime-ipc-v1.md "Connection and handshake").
/// A latest-wins hub (retainsLatest) replays the latest value on subscribe: a late-joining subscriber
/// also sees the current connection state / capability snapshot, consistent with the in-process broadcaster replaying on subscribe.
final class DeviceRuntimeIPCStreamFanout<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]
    private var finished = false
    private let retainsLatest: Bool
    private var latest: Element?

    init(retainsLatest: Bool = false) {
        self.retainsLatest = retainsLatest
    }

    func subscribe(
        _ policy: AsyncStream<Element>.Continuation.BufferingPolicy
    ) -> AsyncStream<Element> {
        let id = UUID()
        let hub = self
        return AsyncStream(bufferingPolicy: policy) { continuation in
            hub.lock.lock()
            if hub.finished {
                continuation.finish()
            } else {
                hub.continuations[id] = continuation
                if let latest = hub.latest {
                    continuation.yield(latest)
                }
            }
            hub.lock.unlock()
            continuation.onTermination = { _ in
                hub.lock.lock()
                hub.continuations.removeValue(forKey: id)
                hub.lock.unlock()
            }
        }
    }

    func yield(_ element: Element) {
        lock.lock()
        if retainsLatest {
            latest = element
        }
        let targets = Array(continuations.values)
        lock.unlock()
        for continuation in targets {
            continuation.yield(element)
        }
    }

    func finish() {
        lock.lock()
        finished = true
        let targets = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for continuation in targets {
            continuation.finish()
        }
    }
}
