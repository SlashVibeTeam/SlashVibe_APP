import Combine
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

@MainActor
public final class ScreenLEDCoordinator: ObservableObject {
    @Published public private(set) var snapshot = ScreenLEDSnapshot(state: .unknown)

    private let port: any ScreenLEDPort
    private let endpoints: any DeviceEndpointSource
    private let currentScreenEndpoint: @Sendable () async -> DeviceEndpointSnapshot?
    private var subscription: AnyCancellable?
    private var observedBinding: EndpointBindingGeneration?
    private var wasReady = false
    private var visible = false
    private var revision: UInt64 = 0
    private var activeRequest: UUID?
    private var requestTask: Task<Void, Never>?

    /// `currentScreenEndpoint` is the Screen endpoint in the numbering `port` answers in,
    /// nil while no physical Screen holds the endpoint.
    public init(
        port: any ScreenLEDPort,
        endpoints: any DeviceEndpointSource,
        currentScreenEndpoint: @escaping @Sendable () async -> DeviceEndpointSnapshot?
    ) {
        self.port = port
        self.endpoints = endpoints
        self.currentScreenEndpoint = currentScreenEndpoint
        let endpoint = endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
        observedBinding = endpoint?.bindingGeneration
        wasReady = endpoint?.status == .ready
        subscription = endpoints.endpointRegistryPublisher.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.connectionChanged() }
        }
    }

    public func appear() {
        visible = true
        connectionChanged(refresh: true)
    }

    public func disappear() {
        visible = false
        revision &+= 1
        requestTask?.cancel()
        requestTask = nil
        activeRequest = nil
    }

    public func refresh() { enqueue(enabled: nil) }

    public func setEnabled(_ enabled: Bool) {
        guard snapshot.state == .available else { return }
        enqueue(enabled: enabled)
    }

    private func enqueue(enabled: Bool?) {
        guard activeRequest == nil else { return }
        let id = UUID()
        activeRequest = id
        requestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.request(enabled: enabled)
            if self.activeRequest == id { self.activeRequest = nil; self.requestTask = nil }
        }
    }

    func connectionChanged(refresh: Bool = false) {
        let endpoint = endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
        let ready = endpoint?.status == .ready
        let changed = observedBinding != endpoint?.bindingGeneration || wasReady != ready
        observedBinding = endpoint?.bindingGeneration
        wasReady = ready
        if changed {
            revision &+= 1
            requestTask?.cancel()
            requestTask = nil
            activeRequest = nil
        }
        guard ready else {
            commit(.init(state: .disconnected))
            return
        }
        if changed { commit(.init(state: .unknown)) }
        if visible && (changed || refresh) { enqueue(enabled: nil) }
    }

    func request(enabled: Bool?) async {
        let endpoint = endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
        guard let endpoint, endpoint.status == .ready else {
            commit(.init(state: .disconnected))
            return
        }
        let revision = self.revision
        commit(.init(state: .working, enabled: snapshot.enabled))
        // The port always talks to the physical Screen, also while the simulated device holds the endpoint.
        let target = await currentScreenEndpoint()
        guard !Task.isCancelled, self.revision == revision else { return }
        guard target != nil else {
            commit(.init(state: .disconnected))
            return
        }
        do {
            let observation = try await port.requestLED(enabled: enabled)
            let answering = await currentScreenEndpoint()
            guard !Task.isCancelled, self.revision == revision else { return }
            let current = endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
            // Both are needed: the reply carries the port's number, which a restarted runtime can repeat.
            guard current?.status == .ready,
                  current?.bindingGeneration == endpoint.bindingGeneration,
                  observation.bindingGeneration == answering?.bindingGeneration else {
                commit(.init(state: .disconnected))
                return
            }
            guard enabled == nil || enabled == observation.enabled else {
                commit(.init(state: .failed, failure: .invalidResponse))
                return
            }
            commit(.init(state: .available, enabled: observation.enabled))
        } catch {
            guard !Task.isCancelled, self.revision == revision else { return }
            let failure = error as? ScreenLEDError ?? .transportFailure(String(describing: error))
            let state: ScreenLEDSnapshot.State
            switch failure {
            case .busy: state = .busy
            case .disconnected: state = .disconnected
            case .unsupported: state = .unsupported
            default: state = .failed
            }
            // After a timeout/failure clear the old value; do not treat a write success or optimistic UI as the LED having changed.
            commit(.init(state: state, failure: failure))
        }
    }

    private func commit(_ value: ScreenLEDSnapshot) {
        if snapshot != value { snapshot = value }
    }
}
