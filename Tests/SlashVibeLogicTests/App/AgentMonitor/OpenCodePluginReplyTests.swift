import Foundation
import JavaScriptCore
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

/// The `server.js` plugin template run in JavaScriptCore: an approval answered on Screen reaches the OpenCode session waiting
/// for it (design/agents/opencode.md "Write-back"). One service process loads one plugin instance per project directory, all
/// instances read the events of every directory, and only the asking directory's instance can answer.
@Suite struct OpenCodePluginReplyTests {

    @Test(.bug(id: "opencode-reply-other-directory", "Allow on the device closed the card while OpenCode kept waiting"),
          arguments: ["once", "reject"])
    func screenAnswerReachesASessionOfAnotherProjectDirectory(_ decision: String) throws {
        let service = try OpenCodeService(screenDecision: decision)
        try service.loadPlugin(directory: "A")
        try service.loadPlugin(directory: "B")

        try service.ask(requestID: "per_1", sessionID: "ses_b", directory: "B")

        #expect(try service.acceptedReplies() == [
            OpenCodeAcceptedReply(directory: "B", sessionID: "ses_b", requestID: "per_1", decision: decision),
        ])
        #expect(try service.reportsToSlashVibe().isEmpty)
    }

    @Test
    func aScreenAnswerNoProjectDirectoryAcceptsIsLoggedWithoutItsContent() throws {
        let service = try OpenCodeService(screenDecision: "once")
        try service.loadPlugin(directory: "A")

        try service.ask(requestID: "per_1", sessionID: "ses_b", directory: "B")

        let reports = try service.reportsToSlashVibe()
        #expect(reports.count == 1)
        let report = try #require(reports.first)
        let context = try JSONDecoder().decode(
            HookInvocationContext.self, from: Data(#"{"captured_at":"2026-11-06T00:00:00Z"}"#.utf8))
        let adapted = OpenCodeObservationAdapter.observations(
            frameID: "report", payload: Data(report.utf8), context: context,
            deliveryMode: .fireAndForget, observedAt: Date())
        guard case .failure(let rejection) = adapted else {
            Issue.record("the report has nothing to show, so it is only logged")
            return
        }
        #expect(rejection.reason == "permission reply accepted by no plugin instance cause=Error")
    }

    @Test
    func screenAnswerStillReachesOpenCodeAfterAnAppUpdateReloadsThePlugin() throws {
        // The service keeps running across the update, with the realm state the earlier plugin version created.
        let service = try OpenCodeService(
            screenDecision: "once",
            priorRealm: """
                globalThis.__slashvibeOpenCode = {
                  bootedAt: Date.now(), seen: new Set(), seenOrder: [], sessions: new Map(), tools: new Map(), pendingAsks: new Map(),
                }
                """)
        try service.loadPlugin(directory: "A")
        try service.loadPlugin(directory: "B")

        try service.ask(requestID: "per_1", sessionID: "ses_b", directory: "B")

        #expect(try service.acceptedReplies() == [
            OpenCodeAcceptedReply(directory: "B", sessionID: "ses_b", requestID: "per_1", decision: "once"),
        ])
    }

    @Test
    func screenAnswerIsNeverSentThroughAnUnloadedProjectDirectory() throws {
        let service = try OpenCodeService(screenDecision: "once")
        try service.loadPlugin(directory: "A")
        try service.loadPlugin(directory: "B")
        try service.loadPlugin(directory: "C")
        try service.unloadPlugin(directory: "A")

        try service.ask(requestID: "per_1", sessionID: "ses_c", directory: "C")

        #expect(try !service.attemptedDirectories().contains("A"))
        #expect(try service.acceptedReplies() == [
            OpenCodeAcceptedReply(directory: "C", sessionID: "ses_c", requestID: "per_1", decision: "once"),
        ])
    }

    @Test
    func aScreenAnswerGivenAfterThePluginReloadsReachesOpenCodeThroughTheNewInstances() throws {
        let service = try OpenCodeService(screenDecision: nil)
        try service.loadPlugin(directory: "A")
        try service.loadPlugin(directory: "B")
        try service.ask(requestID: "per_1", sessionID: "ses_b", directory: "B")

        try service.reloadPlugin()
        try service.answerOnScreen(requestID: "per_1", decision: "once")

        #expect(try service.attemptedDirectories() == ["A", "B"])
        #expect(try service.acceptedReplies() == [
            OpenCodeAcceptedReply(directory: "B", sessionID: "ses_b", requestID: "per_1", decision: "once"),
        ])
        #expect(try service.reportsToSlashVibe().isEmpty)
    }
}

struct OpenCodeAcceptedReply: Equatable, Decodable {
    let directory: String
    let sessionID: String
    let requestID: String
    let decision: String
}

/// One OpenCode service process: a JS realm holding the plugin module, fake plugin contexts and a fake relay process.
///
/// Nothing in it waits on time: every step is a script evaluation, and JavaScriptCore drains the microtask queue before the
/// evaluation returns.
final class OpenCodeService {
    /// What the plugin handed one relay process.
    struct RelayedFrame: Decodable {
        let text: String
        let blocking: Bool
    }

    private let context: JSContext
    private let module: String

    /// - Parameters:
    ///   - screenDecision: what the relay of an approval frame prints as soon as it starts; nil holds it until
    ///     `answerOnScreen`.
    ///   - priorRealm: script run before the plugin module, for state an earlier module left in the realm.
    init(screenDecision: String?, priorRealm: String = "") throws {
        context = try #require(JSContext())
        let file = try #require(OpenCodePluginTemplates.files.first { $0.name == "server.js" })
        var source = try Self.replacingOnce(
            #"import { spawn } from "node:child_process""#, with: "const spawn = world.spawn", in: file.template)
        source = try Self.replacingOnce("export default {", with: "world.plugin = {", in: source)
        // A block, so that evaluating it again is a reload: fresh module bindings over the same realm.
        module = "{\n\(source)\n}"
        try run(Self.runtime)
        if let screenDecision { try run("world.decision = '\(screenDecision)'") }
        try run(priorRealm)
        try run(module)
    }

    func loadPlugin(directory: String) throws {
        try run("world.load('\(directory)')")
    }

    func unloadPlugin(directory: String) throws {
        try run("world.unload('\(directory)')")
    }

    /// Replaces the module and every loaded instance, as a plugin update does inside the running service.
    func reloadPlugin() throws {
        let directories: [String] = try decode("world.loaded()")
        for directory in directories { try unloadPlugin(directory: directory) }
        try run(module)
        for directory in directories { try loadPlugin(directory: directory) }
    }

    /// A session in `directory` starts a turn and asks for a permission; every loaded instance reads the events.
    func ask(requestID: String, sessionID: String, directory: String) throws {
        try run("world.ask('\(requestID)', '\(sessionID)', '\(directory)')")
    }

    /// The held relay of an approval frame prints the decision and exits.
    func answerOnScreen(requestID: String, decision: String) throws {
        try run("world.answer('\(requestID)', '\(decision)')")
    }

    /// The request is answered in OpenCode while no plugin instance reads the event.
    func answerInOpenCodeUnheard(requestID: String) throws {
        try run("world.forget('\(requestID)')")
    }

    func refuseEveryReply() throws {
        try run("world.repliesFail = true")
    }

    func failEveryPendingList() throws {
        try run("world.listsFail = true")
    }

    func attemptedDirectories() throws -> [String] {
        try decode("world.attempts")
    }

    func acceptedReplies() throws -> [OpenCodeAcceptedReply] {
        try decode("world.accepted")
    }

    /// Every frame so far, in the order the plugin sent them.
    func relayedFrames() throws -> [RelayedFrame] {
        try decode("world.frames")
    }

    /// The frames the plugin sent SlashVibe on its own behalf, as the relay reads them.
    func reportsToSlashVibe() throws -> [String] {
        try decode("world.frames.map((frame) => frame.text).filter((text) => JSON.parse(text).type.startsWith('slashvibe.'))")
    }

    private func decode<Value: Decodable>(_ expression: String) throws -> Value {
        let json = try #require(try run("JSON.stringify(\(expression))").toString())
        return try JSONDecoder().decode(Value.self, from: Data(json.utf8))
    }

    @discardableResult
    private func run(_ script: String) throws -> JSValue {
        let value = context.evaluateScript(script)
        try #require(context.exception == nil, "JavaScript exception: \(context.exception?.toString() ?? "")")
        return try #require(value)
    }

    private static func replacingOnce(_ target: String, with replacement: String, in source: String) throws -> String {
        try #require(source.components(separatedBy: target).count == 2, "server.js needs exactly one `\(target)`")
        return source.replacingOccurrences(of: target, with: replacement)
    }

    /// What the module takes from its host: `AbortController`, `spawn` of the relay, and one plugin context per directory.
    private static let runtime = #"""
        class AbortController {
          constructor() {
            const listeners = []
            this.signal = { addEventListener: (_, listener) => listeners.push(listener) }
            this.abort = () => listeners.forEach((listener) => listener())
          }
        }

        globalThis.world = (() => {
          const streams = []
          const instances = {}
          const pending = {}
          const held = {}
          const attempts = []
          const accepted = []
          const frames = []
          let published = 0

          // An event stream that ends when its subscription is aborted.
          function stream(signal) {
            const queue = []
            let closed = false
            let wake = () => {}
            signal.addEventListener("abort", () => {
              closed = true
              wake()
            })
            return {
              push(event) {
                queue.push(event)
                wake()
              },
              async *[Symbol.asyncIterator]() {
                while (!closed) {
                  if (queue.length) yield queue.shift()
                  else await new Promise((resolve) => (wake = resolve))
                }
              },
            }
          }

          function publish(type, data) {
            const event = { id: `evt_${++published}`, type, created: Date.now(), data }
            streams.forEach((events) => events.push(event))
          }

          function pluginContext(directory) {
            const location = { directory: `/work/${directory}` }
            const context = {
              location,
              disposed: false,
              event: {
                subscribe({ signal }) {
                  const events = stream(signal)
                  streams.push(events)
                  return events
                },
              },
              session: { get: async () => ({}) },
              permission: {
                async reply({ sessionID, requestID, decision }) {
                  attempts.push(directory)
                  if (context.disposed || world.repliesFail || pending[requestID]?.directory !== location.directory) {
                    throw new Error(`Permission request not found: ${requestID}`)
                  }
                  delete pending[requestID]
                  accepted.push({ directory, sessionID, requestID, decision })
                  publish("permission.replied", { sessionID, requestID, reply: decision })
                },
                // Scoped to the instance: another directory's list is empty while the request is pending.
                async list({ sessionID }) {
                  if (world.listsFail) throw new Error("list failed")
                  return Object.entries(pending)
                    .filter(([, asked]) => asked.sessionID === sessionID && asked.directory === location.directory)
                    .map(([id]) => ({ id }))
                },
              },
            }
            return context
          }

          // The relay: an approval frame's stays until it is answered or killed, every other one exits at once.
          function spawn(_, args) {
            const noop = () => {}
            let output = noop
            let close = noop
            let closed = false
            const exit = () =>
              Promise.resolve().then(() => {
                if (closed) return
                closed = true
                close()
              })
            return {
              on: (name, listener) => {
                if (name === "close") close = listener
              },
              kill: exit,
              stdout: { on: (_, listener) => (output = listener), resume: noop },
              stdin: {
                on: noop,
                end(text) {
                  const frame = JSON.parse(text)
                  frames.push({ text, blocking: args.includes("--blocking") })
                  Promise.resolve().then(() => {
                    if (frame.type !== "permission.asked") return exit()
                    held[frame.data.id] = (decision) => {
                      output(JSON.stringify({ decision }) + "\n")
                      exit()
                    }
                    if (world.decision) held[frame.data.id](world.decision)
                  })
                },
              },
            }
          }

          return {
            spawn,
            attempts,
            accepted,
            frames,
            load(directory) {
              const context = pluginContext(directory)
              instances[directory] = { context, cleanup: world.plugin.setup(context) }
            },
            unload(directory) {
              instances[directory].context.disposed = true
              instances[directory].cleanup()
              delete instances[directory]
            },
            loaded: () => Object.keys(instances),
            ask(requestID, sessionID, directory) {
              const location = { directory: `/work/${directory}` }
              pending[requestID] = { sessionID, directory: location.directory }
              publish("session.created", { sessionID, location })
              publish("session.execution.started", { sessionID })
              publish("permission.asked", {
                id: requestID, sessionID, action: "shell", resources: ["make"], source: { id: `call_${requestID}` },
              })
            },
            answer(requestID, decision) {
              held[requestID](decision)
            },
            forget(requestID) {
              delete pending[requestID]
            },
          }
        })()
        """#
}
