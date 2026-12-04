import Foundation
import SlashVibeApplication
import SlashVibeDomain
import Testing

/// Plugin provider of session summaries (plugin-link-v1 "Reply digest"): the first ready plugin provides, answers are paired back to requests by id,
/// and when the provider loses its standing in-flight requests are discarded and the next ready plugin takes over.
@Suite
@MainActor
struct PluginReplyDigestProviderTests {
    @MainActor
    private final class World {
        let server = StubLinkServer()
        let provider: PluginReplyDigestProvider
        var generationChanges = 0

        init(responseTimeout: Duration = .seconds(60)) {
            provider = PluginReplyDigestProvider(
                linkServer: server, language: { "zh-Hans" }, responseTimeout: responseTimeout)
        }

        @MainActor
        func start() async {
            provider.onGenerationChanged = { [unowned self] in self.generationChanges += 1 }
            provider.start()
        }

        @MainActor
        func connectAndReady(_ pluginID: String) async {
            await server.emit(.connected(pluginID: pluginID))
            await server.emit(.ready(pluginID: pluginID))
            await server.emitReplyDigest(.ready(pluginID: pluginID))
        }

        @MainActor
        func requests() async -> [(pluginID: String, request: DevicePluginReplyDigestRequest)] {
            await server.sentReplyDigestRequests
        }

        /// Waits for the event streams to deliver (each stream is consumed by its own task).
        @MainActor
        func until(_ condition: @MainActor () async -> Bool) async {
            for _ in 0..<400 {
                if await condition() { return }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private func startDigest(_ world: World, reply: String = "reply") -> Task<Result<String, AgentReplyDigestError>, Never> {
        Task { @MainActor in
            do throws(AgentReplyDigestError) {
                return .success(try await world.provider.digest(reply, task: "task"))
            } catch {
                return .failure(error)
            }
        }
    }

    @Test
    func firstReadyPluginProvidesAndGetsTheRequestWithLanguage() async throws {
        let world = World()
        await world.start()
        #expect(world.provider.generation == nil)
        await world.connectAndReady("a")
        await world.until { world.provider.generation != nil }
        await world.connectAndReady("b")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(world.provider.generation == 1)

        let task = startDigest(world, reply: "Original reply")
        await world.until { await world.requests().count == 1 }
        let sent = try #require(await world.requests().first)
        #expect(sent.pluginID == "a")
        #expect(sent.request.reply == "Original reply")
        #expect(sent.request.task == "task")
        #expect(sent.request.language == "zh-Hans")

        // An answer from another plugin with the same id does not count.
        await world.server.emitReplyDigest(.result(pluginID: "b", requestID: sent.request.id, text: "- not this one"))
        await world.server.emitReplyDigest(.result(pluginID: "a", requestID: sent.request.id, text: "- rewritten"))
        #expect(await task.value == .success("- rewritten"))
    }

    @Test
    func failuresAndBlankResultsComeBackAsErrors() async throws {
        let world = World()
        await world.start()
        await world.connectAndReady("a")
        await world.until { world.provider.generation != nil }

        let settings = startDigest(world)
        await world.until { await world.requests().count == 1 }
        let failure = AgentReplyDigestError.needsSettings(category: "unauthorized", message: "Key rejected")
        await world.server.emitReplyDigest(.failed(pluginID: "a", requestID: await world.requests()[0].request.id, error: failure))
        #expect(await settings.value == .failure(failure))

        let blank = startDigest(world)
        await world.until { await world.requests().count == 2 }
        await world.server.emitReplyDigest(.result(pluginID: "a", requestID: await world.requests()[1].request.id, text: " \n"))
        #expect(await blank.value == .failure(.emptyResult))
    }

    @Test
    func readyAgainStartsOverWithANewGeneration() async {
        let world = World()
        await world.start()
        await world.connectAndReady("a")
        await world.until { world.provider.generation == 1 }
        await world.server.emitReplyDigest(.ready(pluginID: "a"))
        await world.until { world.provider.generation == 2 }
        #expect(world.provider.generation == 2)
    }

    @Test
    func losingTheProviderVoidsInFlightRequestsAndTheNextReadyPluginTakesOver() async {
        let world = World()
        await world.start()
        await world.connectAndReady("a")
        await world.connectAndReady("b")
        await world.until { world.provider.generation == 1 }

        let inFlight = startDigest(world)
        await world.until { await world.requests().count == 1 }
        await world.server.emitReplyDigest(.unavailable(pluginID: "a", reason: "notConfigured"))
        #expect(await inFlight.value == .failure(.unavailable))
        await world.until { world.provider.generation == 2 }
        #expect(world.provider.generation == 2)

        let next = startDigest(world)
        await world.until { await world.requests().count == 2 }
        #expect(await world.requests()[1].pluginID == "b")
        // b disconnects (including process exit after being disabled): no provider any more.
        await world.server.emit(.closed(pluginID: "b"))
        #expect(await next.value == .failure(.unavailable))
        await world.until { world.provider.generation == nil }
        #expect(world.provider.generation == nil)
        #expect(await startDigest(world).value == .failure(.unavailable))
    }

    @Test
    func aNewConnectionMustDeclareReadinessAgain() async {
        let world = World()
        await world.start()
        await world.connectAndReady("a")
        await world.until { world.provider.generation == 1 }
        await world.server.emit(.connected(pluginID: "a"))
        await world.until { world.provider.generation == nil }
        #expect(world.provider.generation == nil)
    }

    @Test
    func unansweredRequestTimesOut() async {
        let world = World(responseTimeout: .milliseconds(50))
        await world.start()
        await world.connectAndReady("a")
        await world.until { world.provider.generation != nil }
        #expect(await startDigest(world).value == .failure(.noResponse))
    }
}
