import Combine
import SlashVibeDomain
import SlashVibeDeviceProtocols

@MainActor
public final class ScreenLEDCoordinator: ObservableObject {
    @Published private var displayed = ScreenLEDSnapshot(state: .unknown)
    public var snapshot: ScreenLEDSnapshot {
        // A new binding can arrive before the UI consumes the stream.
        if displayed.enabled != nil, endpoints.endpointState.screen?.readyLEDBinding != binding {
            return .init(state: .disconnected)
        }
        return displayed
    }

    private let port: any ScreenLEDPort
    private let endpoints: any DeviceEndpointSource
    private var subscription: Task<Void, Never>?
    private var binding: EndpointBindingGeneration?
    private var visible = false
    private var requestTask: Task<Void, Never>?

    public init(port: any ScreenLEDPort, endpoints: any DeviceEndpointSource) {
        self.port = port
        self.endpoints = endpoints
        connectionChanged(endpoints.endpointState.screen)
        let changes = endpoints.makeEndpointStream()
        subscription = Task { [weak self] in
            for await value in changes {
                guard let self, !Task.isCancelled else { return }
                guard value == self.endpoints.endpointState else { continue }
                self.connectionChanged(value.screen)
            }
        }
    }

    deinit {
        subscription?.cancel()
        requestTask?.cancel()
    }

    public func appear() {
        visible = true
        connectionChanged(endpoints.endpointState.screen, refresh: true)
    }

    public func disappear() {
        visible = false
        cancelRequest()
    }

    public func refresh() { enqueue(enabled: nil) }

    public func setEnabled(_ enabled: Bool) {
        guard snapshot.state == .available else { return }
        enqueue(enabled: enabled)
    }

    private func cancelRequest() {
        requestTask?.cancel()
        requestTask = nil
    }

    private func enqueue(enabled: Bool?) {
        guard visible, requestTask == nil, let binding else { return }
        let request = ScreenLEDRequest(binding: binding, enabled: enabled)
        requestTask = Task { [weak self, endpoints, port] in
            guard !Task.isCancelled else { return }
            self?.commit(.init(state: .working, enabled: self?.snapshot.enabled))
            let result = await request.readback(port: port, endpoints: endpoints)
            // Only cancellation can free the slot before this task completes.
            guard let self, !Task.isCancelled else { return }
            self.requestTask = nil
            self.commit(endpoints.endpointState.screen?.readyLEDBinding == binding
                ? result : .init(state: .disconnected))
        }
    }

    private func connectionChanged(_ endpoint: DeviceEndpointSnapshot?, refresh: Bool = false) {
        let current = endpoint?.readyLEDBinding
        let changed = binding != current
        if changed { cancelRequest() }
        binding = current
        guard current != nil else {
            commit(.init(state: .disconnected))
            return
        }
        if changed { commit(.init(state: .unknown)) }
        if changed || refresh { enqueue(enabled: nil) }
    }

    private func commit(_ value: ScreenLEDSnapshot) {
        if displayed != value { displayed = value }
    }
}
