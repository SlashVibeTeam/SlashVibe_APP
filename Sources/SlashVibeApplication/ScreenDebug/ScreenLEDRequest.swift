import SlashVibeDomain
import SlashVibeDeviceProtocols

extension DeviceEndpointSnapshot {
    var readyLEDBinding: EndpointBindingGeneration? {
        status == .ready ? bindingGeneration : nil
    }
}

/// A write belongs to the device that was visible when the user toggled it.
/// Only a matching readback from that binding can confirm the new value.
struct ScreenLEDRequest: Sendable {
    let binding: EndpointBindingGeneration
    let enabled: Bool?

    @concurrent
    func readback(port: any ScreenLEDPort, endpoints: any DeviceEndpointSource) async -> ScreenLEDSnapshot {
        guard !Task.isCancelled, endpoints.endpointState.screen?.readyLEDBinding == binding else {
            return .init(state: .disconnected)
        }
        do {
            let observation = try await port.requestLED(enabled: enabled)
            guard observation.bindingGeneration == binding else { return .init(state: .disconnected) }
            guard enabled == nil || enabled == observation.enabled else {
                return .init(state: .failed, failure: .invalidResponse)
            }
            return .init(state: .available, enabled: observation.enabled)
        } catch {
            let failure = error as? ScreenLEDError ?? .transportFailure(String(describing: error))
            let state: ScreenLEDSnapshot.State
            switch failure {
            case .busy: state = .busy
            case .disconnected: state = .disconnected
            case .unsupported: state = .unsupported
            default: state = .failed
            }
            // A failed write leaves the actual LED value unknown.
            return .init(state: state, failure: failure)
        }
    }
}
