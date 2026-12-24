import Combine
import SlashVibeApplication
import SlashVibeDomain

/// App-scoped projection so reopening the dashboard can show the current totals immediately.
@MainActor
final class HomeStatsStore: ObservableObject {
    @Published private(set) var monthlyStats: MonthlyUsageStats?

    private let coordinator: HomeStatsCoordinator
    private let voiceWrites: AnyCancellable
    private var observation: Task<Void, Never>?

    init(coordinator: HomeStatsCoordinator, voiceWrites: AnyPublisher<Void, Never>) {
        self.coordinator = coordinator
        self.voiceWrites = voiceWrites.sink { coordinator.voiceUsageDidPersist() }
        observation = Task { [weak self] in
            await coordinator.start()
            for await stats in await coordinator.makeSnapshotStream() {
                guard !Task.isCancelled else { return }
                self?.monthlyStats = stats
            }
        }
    }

    deinit {
        observation?.cancel()
    }

    func shutdown() async {
        voiceWrites.cancel()
        observation?.cancel()
        await coordinator.shutdown()
    }
}
