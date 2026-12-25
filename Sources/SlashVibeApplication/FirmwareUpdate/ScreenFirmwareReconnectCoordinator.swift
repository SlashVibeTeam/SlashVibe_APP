import Combine
import SlashVibeDeviceProtocols

/// Checks a pending Screen, controller or receiver update each time the physical Screen gets a new ready binding: the
/// Screen restarts or is replugged, and the result must not wait for someone to open the firmware page. The check is
/// `DeviceFirmwareWorkflowCoordinator.refresh()`, which reads the device only while a record is pending.
/// While another operation holds the Screen nothing can be read, so the check waits for it to end.
///
/// A check that leaves the outcome unknown is repeated while that binding lasts: new firmware verifies itself for up to 20 s
/// after its first boot before it confirms or rolls back.
///
/// A check can restart the Screen and nobody asked for this one, so it waits while voice is busy. Voice that starts during
/// a check holds its restart, and these repeats send it afterwards.
@MainActor
public final class ScreenFirmwareReconnectCoordinator {
    private let endpoints: any DeviceEndpointSource
    private let currentScreenEndpoint: @Sendable () async -> DeviceEndpointSnapshot?
    private let workflow: DeviceFirmwareWorkflowCoordinator
    private let isVoiceBusy: @Sendable () async -> Bool
    private let recheckLimit: Int
    private let recheckDelayNanoseconds: UInt64
    private let sleep: @Sendable (UInt64) async throws -> Void
    private var subscription: AnyCancellable?
    /// The binding checked last and its check, which tests await.
    private(set) var checkedGeneration: EndpointBindingGeneration?
    private(set) var check: Task<Void, Never>?
    private var pause: Task<Void, Never>?

    /// `currentScreenEndpoint` is nil while no physical Screen holds the endpoint, the same answer the update coordinator checks against.
    public init(
        endpoints: any DeviceEndpointSource,
        currentScreenEndpoint: @escaping @Sendable () async -> DeviceEndpointSnapshot?,
        workflow: DeviceFirmwareWorkflowCoordinator,
        isVoiceBusy: @escaping @Sendable () async -> Bool,
        recheckLimit: Int = 8,
        recheckDelayNanoseconds: UInt64 = 3_000_000_000,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = {
            try await Task.sleep(nanoseconds: $0)
        }
    ) {
        self.endpoints = endpoints
        self.currentScreenEndpoint = currentScreenEndpoint
        self.workflow = workflow
        self.isVoiceBusy = isVoiceBusy
        self.recheckLimit = recheckLimit
        self.recheckDelayNanoseconds = recheckDelayNanoseconds
        self.sleep = sleep
        subscription = endpoints.endpointRegistryPublisher.sink { [weak self] _ in
            // The store publishes before its commit is complete; read the registry afterwards.
            Task { @MainActor [weak self] in self?.registryChanged() }
        }
    }

    private var screen: DeviceEndpointSnapshot? {
        endpoints.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
    }

    private func registryChanged() {
        guard let screen, screen.status == .ready, screen.bindingGeneration != checkedGeneration else { return }
        checkedGeneration = screen.bindingGeneration
        // The older binding stops waiting here. A read it has in flight finishes first: one check at a time.
        pause?.cancel()
        check = Task { [weak self, previous = check] in
            await previous?.value
            await self?.confirm(screen.bindingGeneration)
        }
    }

    private func confirm(_ binding: EndpointBindingGeneration) async {
        var checks = 0
        // The simulated device has ready bindings too, and no update to confirm.
        while isCurrent(binding), await currentScreenEndpoint() != nil {
            // Waiting for voice or for another operation is not a check: neither may use up the rechecks.
            if !(await isVoiceBusy()), await workflow.refreshUnlessHeld() {
                // Voice that began during the check held its restart, so that check does not use up a recheck.
                if !(await isVoiceBusy()) { checks += 1 }
                guard await workflow.snapshot().phase == .outcomeUnknown, checks <= recheckLimit else { return }
            }
            guard isCurrent(binding) else { return }
            // Only the wait is cancelled by a newer binding, never a read or a restart under way.
            let wait = Task { [sleep, recheckDelayNanoseconds] in
                _ = try? await sleep(recheckDelayNanoseconds)
            }
            pause = wait
            await wait.value
        }
    }

    /// A maintenance session degrades the binding without replacing it.
    private func isCurrent(_ binding: EndpointBindingGeneration) -> Bool {
        guard binding == checkedGeneration, let screen, screen.bindingGeneration == binding else { return false }
        return screen.status == .ready || screen.status == .degraded
    }
}
