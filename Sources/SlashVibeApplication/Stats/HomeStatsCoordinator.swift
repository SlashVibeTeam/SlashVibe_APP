import Foundation
import SlashVibeDomain

/// One application lifetime owns one consumer of the token tracker's single-use stream.
/// Both kinds of write invalidate the same monthly query, so only one pending reread is needed.
public actor HomeStatsCoordinator {
    private let store: any UsageStatsStore
    private let completions: AsyncStream<Void>
    private let clock: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let refreshes = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    private var tokenTask: Task<Void, Never>?
    private var readTask: Task<Void, Never>?
    private var isShutdown = false
    private var subscribers: [UUID: AsyncStream<MonthlyUsageStats>.Continuation] = [:]

    /// The most recent successful read. An unreadable database is distinct from a month with no usage.
    public private(set) var monthlyStats: MonthlyUsageStats?

    public init(
        store: any UsageStatsStore,
        completions: AsyncStream<Void>,
        clock: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.store = store
        self.completions = completions
        self.clock = clock
        self.log = log
    }

    deinit {
        tokenTask?.cancel()
        readTask?.cancel()
        for subscriber in subscribers.values { subscriber.finish() }
    }

    public func start() {
        guard !isShutdown, readTask == nil else { return }
        let (stream, pulse) = refreshes
        pulse.yield(())
        tokenTask = Task { [completions] in
            for await _ in completions {
                guard !Task.isCancelled else { return }
                pulse.yield(())
            }
        }
        readTask = Task { [weak self] in
            for await _ in stream {
                guard !Task.isCancelled else { return }
                await self?.reload()
            }
        }
    }

    public nonisolated func voiceUsageDidPersist() {
        refreshes.continuation.yield(())
    }

    /// Registration and replay share the same actor turn as publication. A slow page needs only the newest totals.
    public func makeSnapshotStream() -> AsyncStream<MonthlyUsageStats> {
        let (stream, subscriber) = AsyncStream.makeStream(of: MonthlyUsageStats.self, bufferingPolicy: .bufferingNewest(1))
        guard !isShutdown else {
            subscriber.finish()
            return stream
        }
        let id = UUID()
        subscribers[id] = subscriber
        subscriber.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        if let monthlyStats { subscriber.yield(monthlyStats) }
        return stream
    }

    /// Terminal. Never attach a second consumer to the cancelled tracker stream.
    public func shutdown() {
        isShutdown = true
        tokenTask?.cancel()
        readTask?.cancel()
        refreshes.continuation.finish()
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers.removeAll()
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func reload() async {
        guard !isShutdown else { return }
        let startedAt = ContinuousClock.now
        do {
            let stats = try await store.monthlyStats(at: clock())
            guard !isShutdown else { return }
            monthlyStats = stats
            for subscriber in subscribers.values { subscriber.yield(stats) }
            let elapsed = startedAt.duration(to: .now).components
            let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
            log("home stats published prompts=\(stats.promptCount) tokens=\(stats.tokenTotalCount) voiceSessions=\(stats.voiceSessionCount) elapsedMs=\(milliseconds)")
        } catch {
            guard !isShutdown else { return }
            log("home stats read failed error=\(error.localizedDescription)")
        }
    }
}
