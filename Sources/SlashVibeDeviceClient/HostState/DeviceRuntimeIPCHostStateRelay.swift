import Foundation
import OSLog
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The lock protects the latest platform observation, binding and tasks. IPC, timers and
/// cancellation run outside it, so a stalled writer cannot block a power notification.
public final class DeviceRuntimeIPCHostStateRelay: @unchecked Sendable {
    private struct Delivery: Equatable, Sendable {
        let state: HostDisplayPowerState
        let generation: EndpointBindingGeneration
    }

    private static let logger = Logger(subsystem: LogSubsystem.identifier, category: "displayPower")
    private let connectionStates: AsyncStream<ScreenConnectionState>
    private let send: @Sendable (HostDisplayPowerState, EndpointBindingGeneration) async throws -> Void
    private let sleepClock: any SleepClock
    private let retryDelays: [Duration]
    private let lock = NSLock()
    private var latestState: HostDisplayPowerState?
    private var generation: EndpointBindingGeneration?
    private var confirmed: Delivery?
    private var blocked: Delivery?
    private var retryCount = 0
    private var retryEpoch: UInt64 = 0
    private var connectionTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var stopped = false

    public convenience init(
        connectionStates: AsyncStream<ScreenConnectionState>,
        send: @escaping @Sendable (HostDisplayPowerState, EndpointBindingGeneration) async throws -> Void
    ) {
        self.init(connectionStates: connectionStates, sleepClock: ContinuousSleepClock(),
                  retryDelays: [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2)], send: send)
    }

    init(
        connectionStates: AsyncStream<ScreenConnectionState>,
        sleepClock: any SleepClock,
        retryDelays: [Duration],
        send: @escaping @Sendable (HostDisplayPowerState, EndpointBindingGeneration) async throws -> Void
    ) {
        self.connectionStates = connectionStates
        self.sleepClock = sleepClock
        self.retryDelays = retryDelays
        self.send = send
    }

    public func start() {
        lock.withLock {
            guard connectionTask == nil, !stopped else { return }
            connectionTask = Task { [weak self, connectionStates] in
                for await state in connectionStates {
                    guard !Task.isCancelled else { return }
                    self?.receiveConnection(state)
                }
                self?.receiveConnection(.disconnected)
            }
        }
    }

    public func update(_ state: HostDisplayPowerState) {
        let retry = lock.withLock { () -> Task<Void, Never>? in
            guard !stopped, latestState != state || blocked != nil else { return nil }
            latestState = state
            return restartRetriesLocked()
        }
        retry?.cancel()
    }

    public func stop() {
        let tasks = lock.withLock {
            stopped = true
            let tasks = [connectionTask, sendTask, retryTask]
            connectionTask = nil
            sendTask = nil
            retryTask = nil
            return tasks
        }
        for task in tasks { task?.cancel() }
    }

    deinit { stop() }

    private var desired: Delivery? {
        guard let latestState, let generation else { return nil }
        return Delivery(state: latestState, generation: generation)
    }

    private func receiveConnection(_ state: ScreenConnectionState) {
        let next = state.phase == .ready ? state.bindingGeneration : nil
        let obsolete = lock.withLock { () -> [Task<Void, Never>?] in
            guard !stopped, next != generation || state.phase == .ready else { return [] }
            var writer: Task<Void, Never>?
            if next != generation {
                generation = next
                confirmed = nil
                // Retain the writer slot until the old IPC call has actually returned.
                writer = sendTask
            }
            return [writer, restartRetriesLocked()]
        }
        for task in obsolete { task?.cancel() }
    }

    /// A power change or a fresh ready report ends the backoff, including after the budget was exhausted.
    private func restartRetriesLocked() -> Task<Void, Never>? {
        let obsolete = retryTask
        retryEpoch += 1
        retryTask = nil
        retryCount = 0
        blocked = nil
        scheduleSendLocked()
        return obsolete
    }

    private func scheduleSendLocked() {
        guard sendTask == nil, retryTask == nil, let delivery = desired,
              delivery != confirmed, delivery != blocked else { return }
        // A failed write may already have changed the Screen. A reversal must be sent again.
        confirmed = nil
        sendTask = Task { [weak self, send, retryEpoch] in
            do {
                try Task.checkCancellation()
                try await send(delivery.state, delivery.generation)
                Self.logger.notice("Host display state sent state=\(delivery.state.rawValue, privacy: .public) generation=\(delivery.generation.rawValue)")
                self?.complete(delivery, epoch: retryEpoch, error: nil)
            } catch {
                if !Task.isCancelled {
                    Self.logger.error("Host display state delivery failed state=\(delivery.state.rawValue, privacy: .public) generation=\(delivery.generation.rawValue) error=\(String(describing: error), privacy: .public)")
                }
                self?.complete(delivery, epoch: retryEpoch, error: error)
            }
        }
    }

    private func complete(_ delivery: Delivery, epoch: UInt64, error: (any Error)?) {
        lock.withLock {
            sendTask = nil
            guard !stopped else { return }
            defer { scheduleSendLocked() }
            guard !Task.isCancelled, delivery == desired else { return }
            guard let error else {
                confirmed = delivery
                retryCount = 0
                return
            }
            // A late failure cannot consume a fresh retry budget, even for the same target.
            guard retryEpoch == epoch else { return }
            if Self.isRetryable(error), retryCount < retryDelays.count {
                scheduleRetryLocked()
            } else {
                blocked = delivery
                Self.logger.error("Host display state remains unsynchronized state=\(delivery.state.rawValue, privacy: .public) generation=\(delivery.generation.rawValue)")
            }
        }
    }

    private func scheduleRetryLocked() {
        let delay = retryDelays[retryCount]
        retryCount += 1
        retryTask = Task { [weak self, sleepClock, retryEpoch] in
            do {
                try await sleepClock.sleep(for: delay)
                self?.retryDidFinish(epoch: retryEpoch, failed: false)
            } catch {
                guard !Task.isCancelled else { return }
                Self.logger.error("Host display retry timer failed: \(String(describing: error), privacy: .public)")
                self?.retryDidFinish(epoch: retryEpoch, failed: true)
            }
        }
    }

    private func retryDidFinish(epoch: UInt64, failed: Bool) {
        lock.withLock {
            guard !stopped, retryEpoch == epoch else { return }
            retryTask = nil
            if failed { blocked = desired }
            scheduleSendLocked()
        }
    }

    /// The device-side `CDCTransportError` arrives across the wire with its case name as domainTag (see
    /// "Domain error forwarding" in `DeviceRuntimeIPCGlue`); here it is classified by tag, without depending on
    /// the device module's error type. Retryable is the case where the runtime temporarily cannot write.
    private static func isRetryable(_ error: any Error) -> Bool {
        guard let error = error as? DeviceRuntimeIPCConnectionError else { return false }
        switch error {
        case .connectFailed:
            return false
        case .connClosed, .timeout, .capacityExceeded:
            return true
        case .ipc(_, let tag, _):
            return ["notConnected", "maintenanceSessionBusy", "maintenanceSessionReleased",
                    "runtimeSuspended", "staleWrite"].contains(tag)
        }
    }
}
