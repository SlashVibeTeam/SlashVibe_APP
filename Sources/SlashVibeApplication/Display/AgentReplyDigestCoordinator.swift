import Combine
import Foundation
import SlashVibeDomain

/// Digest state seen by the settings page.
public struct AgentReplyDigestSnapshot: Equatable, Sendable {
    /// A plugin is providing digests (digests are enabled).
    public var isAvailable = false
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

/// The board's narrow interface for short texts: when the board is rebuilt it takes what exists, then registers the replies currently visible.
@MainActor
public protocol AgentReplyDigestProviding: AnyObject {
    /// Original reply → short text. A reply not rewritten yet is not in the table, and the board shows the original.
    var digests: [String: String] { get }
    func noteVisibleReplies(_ replies: [VisibleAgentReply])
}

/// Unofficial feature. The latest final reply of each session card on the device board is handed to the digest plugin and rewritten into short text; results stay in memory,
/// including the turn that ended before the plugin became ready (when the plugin becomes ready after a turn ends, that turn is still digested). Only this turn's task and reply are sent,
/// not the session's other turns; the same reply is rewritten only once (once its result is in the table it is not sent again).
/// Does nothing when no plugin provides digests; a reply whose rewrite failed keeps its original text. Requests go out in board order, at most `maximumConcurrentRequests` at a time.
/// Every time the provider becomes ready (`generation` takes a new value) it starts over: the "settings need changing" stop and failure records are cleared, and undigested replies are retried at once.
@MainActor
public final class AgentReplyDigestCoordinator: ObservableObject, AgentReplyDigestProviding {
    /// A reply that failed temporarily (network, rate limit, service error) is retried only after this long.
    public static let retryInterval: TimeInterval = 60
    static let maximumEntries = 200
    /// At startup the board has up to 20 replies to rewrite, about 4 seconds each: a few in parallel so the first screen does not wait over a minute.
    public static let maximumConcurrentRequests = 3

    @Published public private(set) var snapshot = AgentReplyDigestSnapshot()
    public private(set) var digests: [String: String] = [:]
    /// New short text is available: have the board rebuilt.
    public var onDigestsChanged: (@MainActor () -> Void)?

    private let digester: any AgentReplyDigesting
    private let now: @MainActor () -> Date
    private let log: @Sendable (String) -> Void
    /// Short texts already produced: they are registered again as the replies on the cards, and must not be rewritten again as new replies.
    private var produced: Set<String> = []
    private var failedAt: [String: Date] = [:]
    private var pending: [VisibleAgentReply] = []
    private var inFlight: Set<String> = []
    private var lastGeneration: Int?
    /// A "settings need changing" failure happened since this readiness: no requests until the provider is ready again.
    private var blockedBySettings = false

    public init(
        digester: any AgentReplyDigesting,
        now: @escaping @MainActor () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.digester = digester
        self.now = now
        self.log = log
        // The provider arrived, left or became ready again: rebuild the board, register the visible replies during the rebuild, and start (or stop) per the new state.
        digester.onGenerationChanged = { [weak self] in self?.onDigestsChanged?() }
    }

    public func noteVisibleReplies(_ replies: [VisibleAgentReply]) {
        let current = digester.generation
        if current != lastGeneration {
            lastGeneration = current
            blockedBySettings = false
            failedAt.removeAll()
            update { $0.isAvailable = current != nil; $0.lastFailure = nil }
            // No provider any more: back to the original text. The board was already built with the old table this time, so build it again.
            if current == nil, !digests.isEmpty {
                digests.removeAll()
                produced.removeAll()
                onDigestsChanged?()
            }
        }
        guard current != nil, !blockedBySettings else { pending = []; return }
        let time = now()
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
        // The provider changed or became ready again during the request: this result does not count; start over with the new round.
        guard usedGeneration == digester.generation else { startNextIfIdle(); return }
        switch result {
        case .success(let short):
            if digests.count >= Self.maximumEntries {
                digests.removeAll()
                produced.removeAll()
            }
            digests[reply] = short
            produced.insert(short)
            failedAt[reply] = nil
            // Other concurrent requests may succeed after a "settings need changing" failure: keep the reason until the provider is ready again.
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

    private func update(_ change: (inout AgentReplyDigestSnapshot) -> Void) {
        var next = snapshot
        change(&next)
        if next != snapshot { snapshot = next }
    }
}
