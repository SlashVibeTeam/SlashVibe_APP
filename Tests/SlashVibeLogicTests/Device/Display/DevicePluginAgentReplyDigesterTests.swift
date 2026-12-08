import Foundation
import SlashVibeApplication
import SlashVibeDomain
import Testing

/// Reply digests from device plugins (plugin-link-v1 "Reply digest"): the first ready plugin provides, answers are paired back to requests by id,
/// and when the digest plugin loses its standing in-flight requests are discarded and the next ready plugin takes over.
@Suite
@MainActor
struct DevicePluginAgentReplyDigesterTests {
    @MainActor
    private final class World {
        let server = StubLinkServer()
        let digester: DevicePluginAgentReplyDigester
        var generationChanges = 0

        init(responseTimeout: Duration = .seconds(60)) {
            digester = DevicePluginAgentReplyDigester(
                linkServer: server, language: { "zh-Hans" }, responseTimeout: responseTimeout)
        }

        @MainActor
        func start() async {
            digester.onGenerationChanged = { [unowned self] in self.generationChanges += 1 }
            digester.start()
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
    }

    private func startDigest(_ world: World, reply: String = "reply") -> Task<Result<String, AgentReplyDigestError>, Never> {
        Task { @MainActor in
            do throws(AgentReplyDigestError) {
                return .success(try await world.digester.digest(reply, task: "task"))
            } catch {
                return .failure(error)
            }
        }
    }

    @Test
    func firstReadyPluginProvidesAndGetsTheRequestWithLanguage() async throws {
        let world = World()
        await world.start()
        #expect(world.digester.generation == nil)
        await world.connectAndReady("a")
        await eventuallyHolds { @MainActor in world.digester.generation != nil }
        await world.connectAndReady("b")

        let task = startDigest(world, reply: "Original reply")
        await eventuallyHolds { @MainActor in await world.requests().count == 1 }
        let sent = try #require(await world.requests().first)
        #expect(sent.pluginID == "a")
        #expect(sent.request.reply == "Original reply")
        #expect(sent.request.task == "task")
        #expect(sent.request.language == "zh-Hans")

        // An answer from another plugin with the same id does not count.
        await world.server.emitReplyDigest(.result(pluginID: "b", requestID: sent.request.id, text: "- not this one"))
        await world.server.emitReplyDigest(.result(pluginID: "a", requestID: sent.request.id, text: "- rewritten"))
        #expect(await task.value == .success("- rewritten"))
        // The second ready plugin queued behind the first instead of taking over.
        #expect(world.digester.generation == 1)
        #expect(world.generationChanges == 1)
    }

    @Test
    func failuresAndBlankResultsComeBackAsErrors() async throws {
        let world = World()
        await world.start()
        await world.connectAndReady("a")
        await eventuallyHolds { @MainActor in world.digester.generation != nil }

        let settings = startDigest(world)
        await eventuallyHolds { @MainActor in await world.requests().count == 1 }
        let failure = AgentReplyDigestError.needsSettings(category: "unauthorized", message: "Key rejected")
        await world.server.emitReplyDigest(.failed(pluginID: "a", requestID: await world.requests()[0].request.id, error: failure))
        #expect(await settings.value == .failure(failure))

        let blank = startDigest(world)
        await eventuallyHolds { @MainActor in await world.requests().count == 2 }
        await world.server.emitReplyDigest(.result(pluginID: "a", requestID: await world.requests()[1].request.id, text: " \n"))
        #expect(await blank.value == .failure(.emptyResult))
    }

    @Test
    func readyAgainStartsOverWithANewGeneration() async {
        let world = World()
        await world.start()
        await world.connectAndReady("a")
        await eventuallyHolds { @MainActor in world.digester.generation == 1 }
        await world.server.emitReplyDigest(.ready(pluginID: "a"))
        await eventuallyHolds { @MainActor in world.digester.generation == 2 }
        #expect(world.digester.generation == 2)
    }

    @Test
    func losingTheDigestPluginVoidsInFlightRequestsAndTheNextReadyPluginTakesOver() async {
        let world = World()
        await world.start()
        await world.connectAndReady("a")
        await world.connectAndReady("b")
        await eventuallyHolds { @MainActor in world.digester.generation == 1 }

        let inFlight = startDigest(world)
        await eventuallyHolds { @MainActor in await world.requests().count == 1 }
        await world.server.emitReplyDigest(.unavailable(pluginID: "a", reason: "notConfigured"))
        #expect(await inFlight.value == .failure(.unavailable))
        await eventuallyHolds { @MainActor in world.digester.generation == 2 }
        #expect(world.digester.generation == 2)

        let next = startDigest(world)
        await eventuallyHolds { @MainActor in await world.requests().count == 2 }
        #expect(await world.requests()[1].pluginID == "b")
        // b disconnects (including process exit after being disabled): no digest plugin any more.
        await world.server.emit(.closed(pluginID: "b"))
        #expect(await next.value == .failure(.unavailable))
        await eventuallyHolds { @MainActor in world.digester.generation == nil }
        #expect(world.digester.generation == nil)
        #expect(await startDigest(world).value == .failure(.unavailable))
    }

    @Test
    func aNewConnectionMustDeclareReadinessAgain() async {
        let world = World()
        await world.start()
        await world.connectAndReady("a")
        await eventuallyHolds { @MainActor in world.digester.generation == 1 }
        await world.server.emit(.connected(pluginID: "a"))
        await eventuallyHolds { @MainActor in world.digester.generation == nil }
        #expect(world.digester.generation == nil)
    }

    @Test
    func unansweredRequestTimesOut() async {
        let world = World(responseTimeout: .milliseconds(50))
        await world.start()
        await world.connectAndReady("a")
        await eventuallyHolds { @MainActor in world.digester.generation != nil }
        #expect(await startDigest(world).value == .failure(.noResponse))
    }
}
