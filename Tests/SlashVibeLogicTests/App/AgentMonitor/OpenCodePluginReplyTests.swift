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
            Reply(directory: "B", sessionID: "ses_b", requestID: "per_1", decision: decision),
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
            Reply(directory: "B", sessionID: "ses_b", requestID: "per_1", decision: "once"),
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
            Reply(directory: "C", sessionID: "ses_c", requestID: "per_1", decision: "once"),
        ])
    }
}

private struct Reply: Equatable, Decodable {
    let directory: String
    let sessionID: String
    let requestID: String
    let decision: String
}

/// One OpenCode service process: a JS realm holding the plugin module, fake plugin contexts and a fake relay process.
///
/// Nothing in it waits on time: every step is a script evaluation, and JavaScriptCore drains the microtask queue before the
/// evaluation returns.
private final class OpenCodeService {
    private let context: JSContext

    /// - Parameters:
    ///   - screenDecision: what the relay of an approval frame prints before it exits.
    ///   - priorRealm: script run before the plugin module, for state an earlier module left in the realm.
    init(screenDecision: String, priorRealm: String = "") throws {
        context = try #require(JSContext())
        let file = try #require(OpenCodePluginTemplates.files.first { $0.name == "server.js" })
        var module = try Self.replacingOnce(
            #"import { spawn } from "node:child_process""#, with: "const spawn = world.spawn", in: file.template)
        module = try Self.replacingOnce("export default {", with: "world.plugin = {", in: module)
        try run(Self.runtime)
        try run("world.decision = '\(screenDecision)'")
        try run(priorRealm)
        try run(module)
    }

    func loadPlugin(directory: String) throws {
        try run("world.load('\(directory)')")
    }

    func unloadPlugin(directory: String) throws {
        try run("world.unload('\(directory)')")
    }

    /// OpenCode asks for a permission in `directory`; every loaded instance reads the event, in load order.
    func ask(requestID: String, sessionID: String, directory: String) throws {
        try run("world.ask('\(requestID)', '\(sessionID)', '\(directory)')")
    }

    func attemptedDirectories() throws -> [String] {
        try decode("world.attempts")
    }

    func acceptedReplies() throws -> [Reply] {
        try decode("world.accepted")
    }

    /// The frames the plugin sent SlashVibe on its own behalf, as the relay reads them.
    func reportsToSlashVibe() throws -> [String] {
        try decode("world.reports")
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
          const cleanups = {}
          const askedIn = {}
          const attempts = []
          const accepted = []
          const reports = []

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

          function pluginContext(directory) {
            return {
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
                  if (askedIn[requestID] !== directory) throw new Error(`Permission request not found: ${requestID}`)
                  accepted.push({ directory, sessionID, requestID, decision })
                },
              },
            }
          }

          // The relay: an approval frame gets the decision line; every relay process then closes.
          function spawn() {
            const noop = () => {}
            let output = noop
            let close = noop
            return {
              on: (name, listener) => {
                if (name === "close") close = listener
              },
              kill: noop,
              stdout: { on: (_, listener) => (output = listener), resume: noop },
              stdin: {
                on: noop,
                end(text) {
                  const frame = JSON.parse(text)
                  Promise.resolve().then(() => {
                    if (frame.type === "permission.asked") output(JSON.stringify({ decision: world.decision }) + "\n")
                    if (frame.type.startsWith("slashvibe.")) reports.push(text)
                    close()
                  })
                },
              },
            }
          }

          return {
            spawn,
            attempts,
            accepted,
            reports,
            load(directory) {
              cleanups[directory] = world.plugin.setup(pluginContext(directory))
            },
            unload(directory) {
              cleanups[directory]()
            },
            ask(requestID, sessionID, directory) {
              askedIn[requestID] = directory
              const event = { id: `evt_${requestID}`, type: "permission.asked", created: Date.now(), data: { id: requestID, sessionID } }
              streams.forEach((events) => events.push(event))
            },
          }
        })()
        """#
}
