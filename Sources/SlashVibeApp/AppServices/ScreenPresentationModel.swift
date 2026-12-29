import Combine
import SlashVibeApplication
import SlashVibeDeviceProtocols

/// App views observe connection and display changes. Navigation and delivery
/// acknowledgements alone must not invalidate the dashboard or settings.
@MainActor
final class ScreenPresentationModel: ObservableObject {
    private var observationTask: Task<Void, Never>?

    @Published private(set) var connectionState: ScreenConnectionState
    @Published private(set) var displayState: DisplayState

    init(coordinator: ScreenCoordinator) {
        let initial = coordinator.snapshot
        connectionState = initial.connectionState
        displayState = initial.displayState
        observationTask = Task { [weak self, coordinator] in
            for await _ in coordinator.makeSnapshotStream() {
                guard let self, !Task.isCancelled else { return }
                // A snapshot queued before a main-thread stall can already be stale.
                let latest = coordinator.snapshot
                if self.connectionState != latest.connectionState { self.connectionState = latest.connectionState }
                if self.displayState != latest.displayState { self.displayState = latest.displayState }
            }
        }
    }

    deinit { observationTask?.cancel() }
}
