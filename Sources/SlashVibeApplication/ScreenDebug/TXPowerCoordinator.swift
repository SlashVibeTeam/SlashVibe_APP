import Combine
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Owns the TX battery sample read from and announced by the P4 runtime, and the local
/// expiry of that sample. Settings request one initial read.
@MainActor
public final class TXPowerCoordinator: ObservableObject {
    @Published public private(set) var snapshot = TXPowerSnapshot(state: .unknown)

    /// A fresh TX percentage reply travels TX → RX → P4 → Mac. P4 HostLink
    /// readiness alone cannot prove that the controller communication is alive.
    public var hasVerifiedDeviceCommunication: Bool {
        guard let endpoint = endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID],
              endpoint.status == .ready,
              endpoint.bindingGeneration == observedBinding,
              snapshot.state == .available,
              let expiresAt else { return false }
        return now() < expiresAt
    }

    private let reader: any TXBatterySource
    private let endpoints: any DeviceEndpointSource
    private let currentScreenEndpoint: @Sendable () async -> DeviceEndpointSnapshot?
    /// Whether the current Screen endpoint is a loopback endpoint (simulated device): it has no controller, so battery level cannot be read.
    private let isSimulatedEndpoint: @MainActor () -> Bool
    private let now: () -> ContinuousClock.Instant
    private var observationRevision: UInt64 = 0
    private var connectionSubscription: AnyCancellable?
    private var queryInFlight = false
    /// The Screen turned ready while a read was in flight, so the read for that ready is still to be made.
    private var isReadPending = false
    private var expirationTask: Task<Void, Never>?
    private var expiresAt: ContinuousClock.Instant?
    /// The binding last observed ready. It is cleared while the Screen is not ready, so that the next
    /// ready is read again, also on a binding already seen connecting or degraded.
    private var observedBinding: EndpointBindingGeneration?

    /// `currentScreenEndpoint` is the Screen endpoint in the numbering `reader` answers in,
    /// nil while no physical Screen holds the endpoint.
    public init(reader: any TXBatterySource, endpoints: any DeviceEndpointSource,
                currentScreenEndpoint: @escaping @Sendable () async -> DeviceEndpointSnapshot?,
                isSimulatedEndpoint: @escaping @MainActor () -> Bool = { false },
                now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.reader = reader
        self.endpoints = endpoints
        self.currentScreenEndpoint = currentScreenEndpoint
        self.isSimulatedEndpoint = isSimulatedEndpoint
        self.now = now
        connectionSubscription = endpoints.endpointRegistryPublisher.sink { [weak self] _ in
            // Keep publication outside the endpoint store's synchronous commit.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectionChanged(self.endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID])
            }
        }
    }

    /// A single bounded read on opening settings; normal updates are the device's change events.
    public func load() async { await refresh() }

    public func receive(_ battery: USBTXBattery, bindingGeneration: EndpointBindingGeneration) {
        guard let endpoint = endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID],
              endpoint.status == .ready, endpoint.bindingGeneration == bindingGeneration else { return }
        observedBinding = bindingGeneration
        observationRevision &+= 1
        ingest(battery, receivedAt: now())
    }

    func connectionChanged(_ endpoint: DeviceEndpointSnapshot?) {
        if isSimulatedEndpoint() {
            clear(.unavailable)
            return
        }
        let readyBinding = endpoint?.status == .ready ? endpoint?.bindingGeneration : nil
        let changed = observedBinding != readyBinding
        observedBinding = readyBinding
        if endpoint?.status == .disconnected || endpoint?.status == .connecting || endpoint?.status == .failed {
            clear(.disconnected)
        } else if endpoint?.status != .ready {
            clear(.unavailable)
        } else if changed {
            clear(.unknown)
            // The device announces only changes. A Screen that just became ready may have announced
            // nothing yet, so read the current sample once. A read already in flight was started
            // before this ready and may answer nothing for it, so this one follows it.
            if queryInFlight {
                isReadPending = true
            } else {
                Task { await refresh() }
            }
        }
    }

    func refresh() async {
        guard !queryInFlight, !Task.isCancelled else { return }
        let endpoint = endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
        guard let endpoint, endpoint.status == .ready || endpoint.status == .degraded else {
            clear(.disconnected)
            return
        }
        guard !isSimulatedEndpoint() else {
            clear(.unavailable)
            return
        }
        queryInFlight = true
        await read(from: endpoint.bindingGeneration)
        queryInFlight = false
        guard isReadPending else { return }
        isReadPending = false
        // A Screen that left ready again is read when it next turns ready. The new task is not
        // cancelled along with the caller of this one.
        if endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]?.status == .ready {
            Task { await refresh() }
        }
    }

    private func read(from binding: EndpointBindingGeneration) async {
        let revision = observationRevision
        // The sample's age starts when the device produced the reply. Counting from the moment
        // the read was sent charges the round trip to the sample, so it never outlives its window.
        let requestedAt = now()
        do {
            let observation = try await reader.readTXBattery()
            let answering = await currentScreenEndpoint()
            guard !Task.isCancelled, observationRevision == revision else { return }
            let current = endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
            // Both are needed: the reply carries the reader's number, which a restarted runtime can repeat.
            guard current?.status == .ready,
                  current?.bindingGeneration == binding,
                  observation.bindingGeneration == answering?.bindingGeneration else {
                connectionChanged(current)
                return
            }
            observedBinding = binding
            ingest(observation.battery, receivedAt: requestedAt)
        } catch {
            guard !Task.isCancelled, observationRevision == revision,
                  endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]?.bindingGeneration
                    == binding else { return }
            switch error {
            case ScreenDebugCommandError.runtimeSuspended:
                clear(.paused)
            case ScreenDebugCommandError.unavailable:
                clear(.disconnected)
            case ScreenDebugCommandError.unsupportedCapability:
                clear(.unavailable)
            default:
                clear(.queryFailed)
            }
        }
    }

    func ingest(_ battery: USBTXBattery, receivedAt: ContinuousClock.Instant) {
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

    func expireIfNeeded() {
        if let expiresAt, now() >= expiresAt { clear(.stale) }
    }

    private func clear(_ state: TXPowerSnapshot.State) {
        expirationTask?.cancel()
        expirationTask = nil
        expiresAt = nil
        commit(.init(state: state))
    }

    private func commit(_ value: TXPowerSnapshot) {
        if snapshot != value { snapshot = value }
    }
}
