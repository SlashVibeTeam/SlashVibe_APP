import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Pushes arrive synchronously in device order. The lock protects sample, deadline and
/// read identity together. No I/O or presentation callback runs in the critical section.
public final class TXPowerCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let reader: any TXBatterySource
    private let endpoints: any DeviceEndpointSource
    private let now: @Sendable () -> ContinuousClock.Instant
    private let snapshots = EndpointStreamFanout<TXPowerSnapshot>(retainsLatest: true)
    private var observed: ScreenEndpointState?
    private var query: UUID?
    private var expirationTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var initialRead: Task<Void, Never>?
    private var expiresAt: ContinuousClock.Instant?

    public init(reader: any TXBatterySource, endpoints: any DeviceEndpointSource,
                now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.reader = reader
        self.endpoints = endpoints
        self.now = now
        snapshots.yield(.init(state: .unknown))
        let changes = endpoints.makeEndpointStream()
        connectionTask = Task { [weak self] in
            for await state in changes {
                guard let self, !Task.isCancelled else { return }
                self.lock.withLock {
                    guard state == self.endpoints.endpointState else { return }
                    self.observe(state, readOnReady: true)
                }
            }
        }
    }

    deinit {
        connectionTask?.cancel()
        initialRead?.cancel()
        expirationTask?.cancel()
    }

    public func makeSnapshotStream() -> AsyncStream<TXPowerSnapshot> {
        snapshots.subscribe(.bufferingNewest(1))
    }

    /// A stale sample cannot certify a physical controller while a disconnect or timer
    /// is still waiting for delivery. Settings and onboarding use the same evidence.
    public var snapshot: TXPowerSnapshot {
        lock.withLock {
            let current = endpoints.endpointState
            if current.isLoopback { return .init(state: .unavailable) }
            guard let value = snapshots.retainedValue else { preconditionFailure("Missing TX power state") }
            guard value.state == .available else { return value }
            guard current.screen?.status == .ready,
                  current.screen?.bindingGeneration == observed?.screen?.bindingGeneration else {
                return .init(state: .disconnected)
            }
            guard let expiresAt, now() < expiresAt else { return .init(state: .stale) }
            return value
        }
    }

    public var hasVerifiedDeviceCommunication: Bool { snapshot.state == .available }

    public func receive(_ battery: USBTXBattery, bindingGeneration: EndpointBindingGeneration) {
        lock.withLock {
            let state = endpoints.endpointState
            guard !state.isLoopback, state.screen?.status == .ready,
                  state.screen?.bindingGeneration == bindingGeneration else { return }
            observe(state, readOnReady: false)
            query = nil
            ingest(battery, receivedAt: now())
        }
    }

    private func observe(_ state: ScreenEndpointState, readOnReady: Bool) {
        guard observed != state else { return }
        let previous = observed
        observed = state
        guard previous?.screen?.bindingGeneration != state.screen?.bindingGeneration
            || previous?.screen?.status != state.screen?.status || previous?.isLoopback != state.isLoopback else { return }
        query = nil
        initialRead?.cancel()
        initialRead = nil
        if state.isLoopback {
            clear(.unavailable)
        } else if state.screen?.status == .ready {
            clear(.unknown)
            if readOnReady {
                initialRead = Task { [weak self] in await self?.refresh(initial: state) }
            }
        } else {
            clear(state.screen?.status == .degraded ? .unavailable : .disconnected)
        }
    }

    public func load() async { await refresh(initial: nil) }

    private func refresh(initial: ScreenEndpointState?) async {
        let id = UUID()
        let request = lock.withLock { () -> DeviceEndpointSnapshot? in
            guard !Task.isCancelled else { return nil }
            let state = endpoints.endpointState
            if let initial {
                guard initial == state, snapshots.retainedValue?.state == .unknown else { return nil }
            }
            observe(state, readOnReady: false)
            guard !state.isLoopback, query == nil, let screen = state.screen,
                  screen.status == .ready || screen.status == .degraded else { return nil }
            query = id
            return screen
        }
        guard let request else { return }
        // Charge the full round trip to the device's freshness window.
        let requestedAt = now()
        let result: Result<TXBatteryObservation, Error>
        do { result = .success(try await reader.readTXBattery()) }
        catch { result = .failure(error) }

        lock.withLock {
            guard query == id else { return }
            query = nil
            let state = endpoints.endpointState
            guard !Task.isCancelled, !state.isLoopback, state.screen?.status == request.status,
                  state.screen?.bindingGeneration == request.bindingGeneration else { return }
            switch result {
            case .success(let observation):
                guard state.screen?.status == .ready, observation.bindingGeneration == request.bindingGeneration else { return }
                ingest(observation.battery, receivedAt: requestedAt)
            case .failure(let error):
                switch error {
                case ScreenDebugCommandError.runtimeSuspended: clear(.paused)
                case ScreenDebugCommandError.unavailable: clear(.disconnected)
                case ScreenDebugCommandError.unsupportedCapability: clear(.unavailable)
                default: clear(.queryFailed)
                }
            }
        }
    }

    private func ingest(_ battery: USBTXBattery, receivedAt: ContinuousClock.Instant) {
        guard battery.freshness == .fresh else {
            clear(battery.freshness == .stale ? .stale : .unavailable)
            return
        }
        guard battery.isValid, battery.percent != nil else { clear(.invalid); return }
        guard let age = battery.ageMilliseconds else {
            preconditionFailure("A fresh battery sample carries its age.")
        }
        // A sample older than its window is stale whatever the device called it.
        let remaining = Int64(USBTXBattery.freshWindowMilliseconds) - Int64(age)
        guard remaining > 0 else { clear(.stale); return }
        let deadline = receivedAt.advanced(by: .milliseconds(remaining))
        guard deadline > now() else { clear(.stale); return }
        expirationTask?.cancel()
        expiresAt = deadline
        commit(.init(state: .available, power: battery))
        expirationTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.expireIfNeeded()
        }
    }

    private func expireIfNeeded() {
        lock.withLock {
            if let expiresAt, now() >= expiresAt { clear(.stale) }
        }
    }

    private func clear(_ state: TXPowerSnapshot.State) {
        expirationTask?.cancel()
        expirationTask = nil
        expiresAt = nil
        commit(.init(state: state))
    }

    private func commit(_ value: TXPowerSnapshot) {
        if snapshots.retainedValue != value { snapshots.yield(value) }
    }
}
