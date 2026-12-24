import Foundation
import SlashVibeDomain

/// Source of truth for microphone subscription service admission (ADR 0008 decision 4 "microphone subscription service"): multiple subscribers
/// coexist, with no preemption and no busy rejection; official dictation and plugin listening run in parallel. Each plugin subscribes to one source at a time,
/// a subscription only expresses access rights, and the audio byte stream is carried by the transport adaptation layer. Subscriptions and display sessions are not coupled to each other, and only end when
/// the subscriber itself exits or the subscribed source becomes invalid; the termination fact is only issued for source invalidation — voluntary unsubscription
/// needs no notification, since the recipient no longer exists when a subscriber exits.
public actor DeviceMicAccessCoordinator {
    private let logHandler: @Sendable (String, LogLevel) -> Void

    /// Plugins currently subscribed and their sources, stably ordered by subscription order; at most one entry per plugin.
    private var subscriptions: [DeviceMicSubscription] = []
    private var deviceUnavailableAt: ContinuousClock.Instant?
    private var listeners: [DeviceMicListener] {
        subscriptions.map { DeviceMicListener(pluginID: $0.link.pluginID, origin: $0.origin) }
    }
    private var snapshotContinuations: [UUID: AsyncStream<DeviceMicAccessSnapshot>.Continuation] = [:]
    private var terminationContinuations: [UUID: AsyncStream<DeviceMicTermination>.Continuation] = [:]

    public init(logHandler: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }) {
        self.logHandler = logHandler
    }

    /// Create a new snapshot subscription stream with an independent buffer; a new subscriber immediately receives the current snapshot.
    public func makeSnapshotStream() -> AsyncStream<DeviceMicAccessSnapshot> {
        let id = UUID()
        let initial = DeviceMicAccessSnapshot(listeners: listeners)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            snapshotContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSnapshotContinuation(id) }
            }
            continuation.yield(initial)
        }
    }

    /// Host termination events are ordered. An overflowing consumer reports the missed notification.
    public func makeTerminationStream() -> AsyncStream<DeviceMicTermination> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingOldest(64)) { continuation in
            terminationContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeTerminationContinuation(id) }
            }
        }
    }

    /// The only write entry of the subscription roster; authorization and source availability are judged in `DeviceMicPluginIngress`, and only after passing do they reach here.
    /// Re-subscribing to the same source is idempotent; re-subscribing with a different source is a switch, with the roster position unchanged.
    @discardableResult
    public func subscribe(
        _ link: DevicePluginLink, origin: DeviceMicOrigin, requestedAt: ContinuousClock.Instant = .now
    ) -> Bool {
        guard !Task.isCancelled, link.isOpen else { return false }
        if origin == .deviceMic, let deviceUnavailableAt, requestedAt <= deviceUnavailableAt { return false }
        let index = subscriptions.firstIndex { $0.link.pluginID == link.pluginID }
        if let index {
            let current = subscriptions[index]
            if current.link === link, current.origin == origin { return true }
            current.revoke()
            subscriptions.remove(at: index)
        }
        let captureID = activeSubscriptions(for: origin).first?.captureID ?? UUID()
        subscriptions.insert(
            DeviceMicSubscription(link: link, origin: origin, captureID: captureID),
            at: index ?? subscriptions.count)
        publishSnapshot()
        logHandler("micAccess subscribed plugin=\(link.pluginID) origin=\(origin.rawValue)", .info)
        return true
    }

    func activeSubscriptions(for origin: DeviceMicOrigin) -> [DeviceMicSubscription] {
        subscriptions.filter { $0.origin == origin && $0.isActive }
    }

    func endCapture(_ id: UUID, origin: DeviceMicOrigin, reason: DeviceMicReason) {
        guard activeSubscriptions(for: origin).first?.captureID == id else { return }
        endAll(origin: origin, reason: reason)
    }

    public func unsubscribe(_ link: DevicePluginLink) {
        remove { $0.link === link }
    }

    func removeClosedLinks() {
        remove { !$0.link.isOpen }
    }

    func stop() {
        remove { _ in true }
    }

    private func remove(where matches: (DeviceMicSubscription) -> Bool) {
        let previous = subscriptions.count
        subscriptions.removeAll {
            guard matches($0) else { return false }
            $0.revoke()
            return true
        }
        if subscriptions.count != previous { publishSnapshot() }
    }

    /// Terminate only this source. A pending check made against a device
    /// that has since disconnected cannot start another capture.
    public func endAll(origin: DeviceMicOrigin, reason: DeviceMicReason) {
        if origin == .deviceMic { deviceUnavailableAt = .now }
        let ended = subscriptions.filter { $0.origin == origin }
        guard !ended.isEmpty else { return }
        remove { $0.origin == origin }
        for subscription in ended where subscription.link.isOpen {
            for continuation in terminationContinuations.values {
                if case .dropped = continuation.yield(DeviceMicTermination(link: subscription.link, reason: reason)) {
                    logHandler("micAccess termination overflow plugin=\(subscription.link.pluginID)", .error)
                }
            }
        }
        logHandler(
            "micAccess endedAll origin=\(origin.rawValue) reason=\(reason.rawValue) count=\(ended.count)",
            .info)
    }

    private func publishSnapshot() {
        let snapshot = DeviceMicAccessSnapshot(listeners: listeners)
        for continuation in snapshotContinuations.values {
            continuation.yield(snapshot)
        }
    }

    private func removeSnapshotContinuation(_ id: UUID) {
        snapshotContinuations[id] = nil
    }

    private func removeTerminationContinuation(_ id: UUID) {
        terminationContinuations[id] = nil
    }
}
