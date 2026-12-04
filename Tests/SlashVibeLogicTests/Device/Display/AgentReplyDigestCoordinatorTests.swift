import Foundation
import SlashVibeApplication
import SlashVibeDomain
import Testing

/// Session summaries (docs/modules/AgentMonitoring/reply-digest.md "Behavior" and "Failure handling"): every visible reply is rewritten once,
/// a failure keeps the original; digests run only while a plugin provider is ready, start over only on a new ready, and go back to the original with no provider.
@Suite
@MainActor
struct AgentReplyDigestCoordinatorTests {
    /// Stand-in for the plugin provider: the test sets `generation`, answers are taken in order; while `gate` is set, requests wait at the gate.
    @MainActor
    private final class FakeDigester: AgentReplyDigesting {
        var generation: Int? = 1 {
            didSet { if generation != oldValue { onGenerationChanged?() } }
        }
        var onGenerationChanged: (@MainActor () -> Void)?
        private(set) var requests: [String] = []
        private(set) var tasks: [String] = []
        var results: [Result<String, AgentReplyDigestError>]
        var gate: Gate?

        init(_ results: [Result<String, AgentReplyDigestError>]) { self.results = results }

        func digest(_ reply: String, task: String) async throws(AgentReplyDigestError) -> String {
            requests.append(reply)
            tasks.append(task)
            if let gate {
                await gate.wait()
                return "short " + String(reply.prefix(3))
            }
            return try (results.isEmpty ? .success("short") : results.removeFirst()).get()
        }
    }

    @MainActor
    private final class World {
        var now = Date(timeIntervalSince1970: 1_785_000_000)
        var changes = 0
        let digester: FakeDigester
        private(set) var coordinator: AgentReplyDigestCoordinator!

        init(_ results: [Result<String, AgentReplyDigestError>] = []) {
            digester = FakeDigester(results)
            coordinator = AgentReplyDigestCoordinator(digester: digester, now: { [unowned self] in self.now })
            coordinator.onDigestsChanged = { [unowned self] in self.changes += 1 }
        }

        /// Waits until all in-flight requests settle.
        func settle() async {
            for _ in 0..<200 { await Task.yield() }
        }
    }

    /// Requests wait at the gate until the test lets them through; `waiting` is the number of requests in flight at once.
    private actor Gate {
        private var continuations: [CheckedContinuation<Void, Never>] = []
        var waiting: Int { continuations.count }

        func wait() async {
            await withCheckedContinuation { continuations.append($0) }
        }

        func openAll() {
            let open = continuations
            continuations = []
            open.forEach { $0.resume() }
        }
    }

    private static func long(_ seed: String) -> String {
        String(repeating: seed + " ", count: 200)
    }

    private static func visible(_ replies: [String]) -> [VisibleAgentReply] {
        // By default these are all new turns that end after digests start.
        replies.map { VisibleAgentReply(task: "task", reply: $0) }
    }

    @Test
    func everyVisibleReplyIsRewrittenOnceWithItsTaskAsBackground() async {
        let world = World([.success("first short"), .success("brief short"), .success("second short")])
        let first = Self.long("a"), second = Self.long("b")
        world.coordinator.noteVisibleReplies(Self.visible([first, "brief", "  ", second, first]))
        await world.settle()
        #expect(Set(world.digester.requests) == [first, "brief", second])
        #expect(world.digester.requests.count == 3)
        #expect(world.digester.tasks == ["task", "task", "task"])
        #expect(world.coordinator.digests == [first: "first short", "brief": "brief short", second: "second short"])
        #expect(world.changes == 3)
        #expect(world.coordinator.snapshot.digestedCount == 3)
        #expect(world.coordinator.snapshot.isAvailable)
    }

    @Test
    func rewrittenTextShownOnTheCardIsNotRewrittenAgain() async {
        let world = World([.success("short")])
        let reply = Self.long("a")
        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await world.settle()
        world.coordinator.noteVisibleReplies(Self.visible(["short"]))
        await world.settle()
        #expect(world.digester.requests == [reply])
    }

    @Test
    func requestsRunConcurrentlyUpToTheLimit() async {
        let world = World()
        let gate = Gate()
        world.digester.gate = gate
        let replies = (0..<6).map { Self.long("c\($0)") }
        world.coordinator.noteVisibleReplies(Self.visible(replies))
        await world.settle()
        #expect(await gate.waiting == AgentReplyDigestCoordinator.maximumConcurrentRequests)
        await gate.openAll()
        await world.settle()
        await gate.openAll()
        await world.settle()
        #expect(world.coordinator.digests.count == replies.count)
    }

    @Test
    func nothingIsSentWithoutAProvider() async {
        let world = World()
        world.digester.generation = nil
        world.coordinator.noteVisibleReplies(Self.visible([Self.long("a")]))
        await world.settle()
        #expect(world.digester.requests.isEmpty)
        #expect(!world.coordinator.snapshot.isAvailable)
    }

    @Test
    func providerBecomingReadyRebuildsTheBoardAndCatchesUpOnTurnsThatEndedBefore() async {
        let world = World()
        world.digester.generation = nil
        world.coordinator.noteVisibleReplies([])
        let before = world.changes
        world.now += 30
        world.digester.generation = 1
        #expect(world.changes == before + 1)
        // The turn that ended before the plugin became ready is digested too.
        let ended = VisibleAgentReply(task: "t", reply: Self.long("old"))
        world.coordinator.noteVisibleReplies([ended])
        await world.settle()
        #expect(world.digester.requests == [ended.reply])
        #expect(world.coordinator.snapshot.isAvailable)

        // The provider becomes ready again (settings changed, reconnect): replies already digested are not sent again.
        world.digester.generation = 2
        world.coordinator.noteVisibleReplies([ended])
        await world.settle()
        #expect(world.digester.requests == [ended.reply])
    }

    @Test
    func settingsFailureStopsFurtherRequestsUntilTheProviderIsReadyAgain() async {
        let failure = AgentReplyDigestError.needsSettings(category: "unauthorized", message: "The service rejected the key")
        let world = World([.failure(failure), .success("short")])
        let replies = (0..<5).map { Self.long("r\($0)") }
        let first = replies[0]
        world.coordinator.noteVisibleReplies(Self.visible(replies))
        await world.settle()
        // Requests sent before the first failure are at most the concurrency limit; later ones are not sent.
        let sentBeforeStop = world.digester.requests.count
        #expect(sentBeforeStop == AgentReplyDigestCoordinator.maximumConcurrentRequests)
        #expect(world.coordinator.snapshot.lastFailure == failure)

        world.coordinator.noteVisibleReplies(Self.visible(replies))
        await world.settle()
        #expect(world.digester.requests.count == sentBeforeStop)

        // After the plugin's settings are fixed it sends replyDigestReady again: a new generation.
        world.digester.generation = 2
        world.coordinator.noteVisibleReplies(Self.visible([first]))
        await world.settle()
        #expect(world.coordinator.digests[first] == "short")
        #expect(world.coordinator.snapshot.lastFailure == nil)
    }

    @Test
    func transientFailureKeepsTheOriginalAndRetriesAfterTheInterval() async {
        let failure = AgentReplyDigestError.transient(category: "network", message: "Cannot reach the model service")
        let world = World([.failure(failure), .success("short")])
        let reply = Self.long("a")
        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await world.settle()
        #expect(world.coordinator.digests.isEmpty)
        #expect(world.coordinator.snapshot.lastFailure == failure)

        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await world.settle()
        #expect(world.digester.requests.count == 1)

        world.now += AgentReplyDigestCoordinator.retryInterval
        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await world.settle()
        #expect(world.coordinator.digests == [reply: "short"])
        #expect(world.coordinator.snapshot.lastFailure == nil)
    }

    @Test
    func noResponseIsRetriedLikeATransientFailure() async {
        let world = World([.failure(.noResponse), .success("short")])
        let reply = Self.long("a")
        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await world.settle()
        #expect(world.coordinator.snapshot.lastFailure == .noResponse)
        world.now += AgentReplyDigestCoordinator.retryInterval
        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await world.settle()
        #expect(world.coordinator.digests == [reply: "short"])
    }

    @Test
    func unchangedRewriteIsKeptWithoutRebuildingTheBoard() async {
        let world = World([.success("Done.")])
        world.coordinator.noteVisibleReplies(Self.visible(["Done."]))
        await world.settle()
        world.coordinator.noteVisibleReplies(Self.visible(["Done."]))
        await world.settle()
        #expect(world.digester.requests == ["Done."])
        #expect(world.changes == 0)
    }

    @Test
    func losingTheProviderBringsBackTheOriginals() async {
        let world = World([.success("short")])
        let reply = Self.long("a")
        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await world.settle()
        #expect(world.changes == 1)

        // The plugin sends replyDigestUnavailable, disconnects or is disabled.
        world.digester.generation = nil
        #expect(world.changes == 2)
        world.coordinator.noteVisibleReplies(Self.visible(["short"]))
        #expect(world.coordinator.digests.isEmpty)
        #expect(world.changes == 3)
        #expect(!world.coordinator.snapshot.isAvailable)
    }

    @Test
    func resultArrivingAfterTheProviderChangedIsDiscarded() async {
        let world = World()
        let gate = Gate()
        world.digester.gate = gate
        let reply = Self.long("a")
        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await world.settle()
        #expect(await gate.waiting == 1)

        // The plugin disconnects during a request (the provider becomes void).
        world.digester.generation = nil
        world.coordinator.noteVisibleReplies(Self.visible([reply]))
        await gate.openAll()
        await world.settle()
        #expect(world.coordinator.digests.isEmpty)
        #expect(world.coordinator.snapshot.digestedCount == 0)
    }
}
