import Combine
import SlashVibeApplication
import SlashVibeDeviceProtocols

/// Publishes TX power changes to App views while the Application coordinator owns business decisions.
@MainActor
final class TXPowerModel: ObservableObject {
    private let coordinator: TXPowerCoordinator
    private var observationTask: Task<Void, Never>?

    @Published private(set) var snapshot: TXPowerSnapshot
    var hasVerifiedDeviceCommunication: Bool { coordinator.hasVerifiedDeviceCommunication }

    init(coordinator: TXPowerCoordinator) {
        self.coordinator = coordinator
        snapshot = coordinator.snapshot
        observationTask = Task { [weak self, coordinator] in
            let snapshots = coordinator.makeSnapshotStream()
            for await _ in snapshots {
                guard let self, !Task.isCancelled else { return }
                let latest = coordinator.snapshot
                if latest != self.snapshot { self.snapshot = latest }
            }
        }
    }

    deinit { observationTask?.cancel() }

    func load() async {
        await coordinator.load()
    }
}
