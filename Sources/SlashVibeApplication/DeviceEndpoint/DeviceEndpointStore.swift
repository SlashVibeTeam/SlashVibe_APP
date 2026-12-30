import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

public struct ScreenEndpointState: Sendable, Equatable {
    public let registry: DeviceEndpointRegistry
    public let isLoopback: Bool

    public var screen: DeviceEndpointSnapshot? { registry[DeviceEndpointStore.primaryScreenEndpointID] }
}

public protocol DeviceEndpointSource: AnyObject, Sendable {
    var endpointState: ScreenEndpointState { get }
    func makeEndpointStream() -> AsyncStream<ScreenEndpointState>
}

extension DeviceEndpointSource {
    public var endpointRegistry: DeviceEndpointRegistry { endpointState.registry }
}

public struct DeviceEndpointConnectionStateIngestion: Sendable, Equatable {
    public let accepted: Bool
    public let currentEndpoint: DeviceEndpointSnapshot

    public var currentBindingGeneration: EndpointBindingGeneration {
        currentEndpoint.bindingGeneration
    }

    public init(accepted: Bool, currentEndpoint: DeviceEndpointSnapshot) {
        self.accepted = accepted
        self.currentEndpoint = currentEndpoint
    }
}

public final class DeviceEndpointStore: DeviceEndpointSource {
    public nonisolated static let primaryScreenEndpointID = LogicalEndpointID(rawValue: "primary-screen")

    // Serialize reduction through publication. A reader sees the entire accepted batch,
    // including the transport kind that belongs to this binding, or the previous value.
    private let writer = NSLock()
    private let states = AsyncStreamFanout<ScreenEndpointState>(retainsLatest: true)
    public var endpointState: ScreenEndpointState {
        guard let state = states.retainedValue else { preconditionFailure("Missing initial Screen endpoint") }
        return state
    }
    public var snapshot: DeviceEndpointRegistry { endpointState.registry }

    public func makeEndpointStream() -> AsyncStream<ScreenEndpointState> {
        states.subscribe(.bufferingNewest(1))
    }

    public init() {
        let screenDescriptor = EndpointDescriptor(
            logicalEndpointID: Self.primaryScreenEndpointID,
            role: .screen
        )
        let registry = DeviceEndpointRegistry(endpoints: [
            Self.primaryScreenEndpointID: DeviceEndpointSnapshot(descriptor: screenDescriptor),
        ])
        states.yield(.init(registry: registry, isLoopback: false))
    }

    @discardableResult
    public func ingestScreenConnectionState(
        _ state: ScreenConnectionState
    ) -> DeviceEndpointConnectionStateIngestion {
        writer.withLock { reduce(state) }
    }

    private func reduce(_ state: ScreenConnectionState) -> DeviceEndpointConnectionStateIngestion {
        let endpointID = Self.primaryScreenEndpointID
        let current = snapshot[endpointID]
        var events: [DeviceEndpointEvent] = []

        if let generation = state.bindingGeneration,
           current == nil || generation > (current?.bindingGeneration ?? .initial) {
            events.append(.bindingStarted(
                descriptor: EndpointDescriptor(logicalEndpointID: endpointID,
                    deviceInstanceIdentity: state.deviceInstanceIdentity, role: .screen),
                trust: nil,
                generation: generation
            ))
        }

        let generation = state.bindingGeneration ?? current?.bindingGeneration ?? .initial

        switch state.phase {
        case .discovering, .connecting:
            if state.bindingGeneration != nil || generation == .initial {
                events.append(.statusChanged(endpointID: endpointID, generation: generation, status: .connecting))
            }

        case .ready:
            guard state.bindingGeneration != nil else { break }
            guard state.deviceInfo != nil else {
                events.append(.statusChanged(endpointID: endpointID, generation: generation, status: .degraded))
                break
            }
            events.append(.ready(
                descriptor: EndpointDescriptor(
                    logicalEndpointID: endpointID,
                    deviceInstanceIdentity: state.deviceInstanceIdentity,
                    role: .screen
                ),
                trust: nil,
                generation: generation
            ))

        case .disconnected:
            if state.bindingGeneration != nil || generation == .initial {
                events.append(.statusChanged(
                    endpointID: endpointID,
                    generation: generation,
                    status: .disconnected
                ))
            }
        case .degraded:
            if state.bindingGeneration != nil || generation == .initial {
                events.append(.statusChanged(
                    endpointID: endpointID,
                    generation: generation,
                    status: .degraded
                ))
            }
        case .failed:
            if state.bindingGeneration != nil || generation == .initial {
                events.append(.statusChanged(
                    endpointID: endpointID,
                    generation: generation,
                    status: .failed
                ))
            }
        }

        let accepted = apply(events, state: state)
        return DeviceEndpointConnectionStateIngestion(
            accepted: accepted,
            currentEndpoint: snapshot[endpointID]!
        )
    }

    private func apply(_ events: [DeviceEndpointEvent], state: ScreenConnectionState) -> Bool {
        guard !events.isEmpty else { return false }
        var next = snapshot
        for event in events {
            let reduction = DeviceEndpointReducer.reduce(event, in: next)
            guard reduction.disposition == .applied else { return false }
            next = reduction.registry
        }
        let previous = endpointState
        let sameBinding = previous.screen?.bindingGeneration == state.bindingGeneration
        let loopback = state.deviceInfo == nil ? sameBinding && previous.isLoopback : state.isLoopback
        let value = ScreenEndpointState(registry: next, isLoopback: loopback)
        if value != previous { states.yield(value) }
        return true
    }
}
