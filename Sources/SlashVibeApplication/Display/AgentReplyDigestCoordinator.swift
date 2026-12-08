import Combine
import Foundation
import SlashVibeDomain

/// Digest progress seen by the settings page; whether digests are on is `AgentReplyDigestCoordinator.isAvailable`.
public struct AgentReplyDigestSnapshot: Equatable, Sendable {
    /// Number of replies rewritten successfully in this run.
    public var digestedCount = 0
    /// The latest failure; cleared by a later success.
    public var lastFailure: AgentReplyDigestError?

    public init() {}
}

/// The original final reply of this turn for one session card on the device board, together with the turn's task (background for the rewrite).
public struct VisibleAgentReply: Equatable, Sendable {
    public var task: String
    public var reply: String

    public init(task: String, reply: String) {
        self.task = task
        self.reply = reply
    }
}

/// Unofficial feature. The latest final reply of each session card on the device board is handed to the digest plugin and rewritten into short text; results stay in memory,
/// including the turn that ended before the plugin became ready (when the plugin becomes ready after a turn ends, that turn is still digested). Only this turn's task and reply are sent,
/// not the session's other turns; the same reply is rewritten only once (once its result is in the table it is not sent again).
/// Does nothing when no plugin provides digests; a reply whose rewrite failed keeps its original text. Requests go out in board order, at most `maximumConcurrentRequests` at a time.
/// Every time the digest plugin becomes ready (`generation` takes a new value) it starts over: the "settings need changing" stop and failure records are cleared, and undigested replies are retried at once.
/// The board reads `digests` when it is rebuilt, then registers the replies it shows through `noteVisibleReplies`.
@MainActor
public final class AgentReplyDigestCoordinator: ObservableObject {
    /// A reply that failed temporarily (network, rate limit, service error) is retried only after this long.
    public static let retryInterval: TimeInterval = 60
    /// Capacity of the result table. When it is full, a new result evicts the oldest entry whose reply is not on the board,
    /// so a rewritten card on the board never falls back to its original and is never sent again. Tied to the board's
    /// size: with ten times the cards the board can show, an entry off the board always exists to evict.
    public static let maximumEntries = 10 * AgentMonitorDisplayProjection.maximumTaskCount
    /// At startup the board has up to 20 replies to rewrite, about 4 seconds each: a few in parallel so the first screen does not wait over a minute.
    public static let maximumConcurrentRequests = 3

    @Published public private(set) var snapshot = AgentReplyDigestSnapshot()
    /// Original reply → short text. A reply not rewritten yet is not in the table, and the board shows the original.
    public private(set) var digests: [String: String] = [:]
    /// New short text is available: have the board rebuilt.
    public var onDigestsChanged: (@MainActor () -> Void)?

    private let digester: any AgentReplyDigester
    private let now: @MainActor () -> Date
    private let log: @Sendable (String) -> Void
    /// Keys of `digests`, oldest first: the eviction order.
    private var digestOrder: [String] = []
    /// The replies registered by the latest board rebuild: evicted only after every other entry.
    private var visibleReplies: Set<String> = []
    private var failedAt: [String: Date] = [:]
    private var pending: [VisibleAgentReply] = []
    private var inFlight: Set<String> = []
    /// A "settings need changing" failure happened since this readiness: no requests until the digest plugin is ready again.
    private var blockedBySettings = false

    public init(
        digester: any AgentReplyDigester,
        now: @escaping @MainActor () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.digester = digester
        self.now = now
        self.log = log
        digester.onGenerationChanged = { [weak self] in self?.generationChanged() }
    }

    /// A plugin is providing digests (digests are enabled).
    public var isAvailable: Bool { digester.generation != nil }

    /// The digest plugin arrived, left or became ready again: start over, then rebuild the board, which registers the visible replies and starts (or stops) requests per the new state.
    private func generationChanged() {
        objectWillChange.send()
        blockedBySettings = false
        failedAt.removeAll()
        update { $0.lastFailure = nil }
        // No digest plugin any more: back to the original text.
        if digester.generation == nil {
            digests.removeAll()
            digestOrder.removeAll()
            pending = []
        }
        onDigestsChanged?()
    }

    public func noteVisibleReplies(_ replies: [VisibleAgentReply]) {
        visibleReplies = Set(replies.map(\.reply))
        guard isAvailable, !blockedBySettings else { pending = []; return }
        let time = now()
        // Short texts already produced are registered again as the replies on the cards, and must not be rewritten again as new replies.
        let produced = Set(digests.values)
        var seen = Set<String>()
        pending = replies.filter { visible in
            let reply = visible.reply
            guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  digests[reply] == nil, !produced.contains(reply), !inFlight.contains(reply),
                  seen.insert(reply).inserted else { return false }
            if let failed = failedAt[reply] { return time.timeIntervalSince(failed) >= Self.retryInterval }
            return true
        }
        startNextIfIdle()
    }

    private func startNextIfIdle() {
        while inFlight.count < Self.maximumConcurrentRequests, !blockedBySettings, !pending.isEmpty {
            guard let generation = digester.generation else { return }
            start(pending.removeFirst(), generation: generation)
        }
    }

    private func start(_ visible: VisibleAgentReply, generation: Int) {
        let reply = visible.reply
        inFlight.insert(reply)
        Task { [weak self, digester] in
            let result: Result<String, AgentReplyDigestError>
            do throws(AgentReplyDigestError) {
                result = .success(try await digester.digest(reply, task: visible.task))
            } catch {
                result = .failure(error)
            }
            self?.finish(reply, generation: generation, result: result)
        }
    }

    private func finish(_ reply: String, generation usedGeneration: Int,
                        result: Result<String, AgentReplyDigestError>) {
        inFlight.remove(reply)
        // The digest plugin changed or became ready again during the request: this result does not count; start over with the new round.
        guard usedGeneration == digester.generation else { startNextIfIdle(); return }
        switch result {
        case .success(let short):
            store(short, for: reply)
            failedAt[reply] = nil
            // Other concurrent requests may succeed after a "settings need changing" failure: keep the reason until the digest plugin is ready again.
            update { snapshot in
                snapshot.digestedCount += 1
                if !blockedBySettings { snapshot.lastFailure = nil }
            }
            if short != reply { onDigestsChanged?() }
        case .failure(let error):
            failedAt[reply] = now()
            if error.needsSettingsChange {
                blockedBySettings = true
                pending = []
            }
            update { $0.lastFailure = error }
            log("Reply digest failed category=\(error.category)")
        }
        startNextIfIdle()
    }

    private func store(_ short: String, for reply: String) {
        if digests[reply] == nil {
            if digests.count >= Self.maximumEntries,
               let evicted = digestOrder.firstIndex(where: { !visibleReplies.contains($0) }) ?? digestOrder.indices.first {
                digests[digestOrder.remove(at: evicted)] = nil
            }
            digestOrder.append(reply)
        }
        digests[reply] = short
    }

    private func update(_ change: (inout AgentReplyDigestSnapshot) -> Void) {
        var next = snapshot
        change(&next)
        if next != snapshot { snapshot = next }
    }
}
