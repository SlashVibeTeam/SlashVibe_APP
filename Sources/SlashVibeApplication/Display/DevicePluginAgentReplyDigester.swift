import Foundation
import SlashVibeDomain

/// Reply digests from device plugins (plugin-link-v1 "Reply digest"): picks the plugin currently providing digests,
/// sends digest requests to it, and pairs its answers back to the requests.
///
/// Only one digest plugin at a time: the plugin that sent `replyDigestReady` first; when it loses its standing (unavailable, disconnected,
/// heartbeat timeout, new connection, process exit after being disabled) the next plugin still ready takes over. Readiness belongs to the connection: a new connection must send it again.
/// Every ready from the digest plugin takes a new `generation`, and the coordinator starts over from it (clearing the settings-level stop).
@MainActor
public final class DevicePluginAgentReplyDigester: AgentReplyDigester {
    /// Leaves headroom beyond the plugin's 30-second model timeout; no answer by then counts as a temporary failure, so it does not hold a concurrency slot.
    public static let defaultResponseTimeout: Duration = .seconds(60)

    public private(set) var generation: Int?
    public var onGenerationChanged: (@MainActor () -> Void)?

    private struct Pending {
        let pluginID: String
        let continuation: CheckedContinuation<Result<String, AgentReplyDigestError>, Never>
    }

    private let linkServer: any DevicePluginLinkServerPort
    private let language: @MainActor () -> String
    private let responseTimeout: Duration
    private let log: @Sendable (String) -> Void
    /// Plugins that sent `replyDigestReady` and have not lost their standing, in order of readiness; the first is the digest plugin.
    private var readyPlugins: [String] = []
    private var lastGeneration = 0
    private var pending: [String: Pending] = [:]
    private var tasks: [Task<Void, Never>] = []

    public init(
        linkServer: any DevicePluginLinkServerPort,
        language: @escaping @MainActor () -> String,
        responseTimeout: Duration = DevicePluginAgentReplyDigester.defaultResponseTimeout,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.linkServer = linkServer
        self.language = language
        self.responseTimeout = responseTimeout
        self.log = log
    }

    public func start() {
        let digestEvents = linkServer.replyDigestEvents
        tasks.append(Task { [weak self] in
            for await event in digestEvents {
                self?.handle(event)
            }
        })
    }

    public func stop() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        for pluginID in readyPlugins { withdraw(pluginID) }
    }

    public func digest(_ reply: String, task: String) async throws(AgentReplyDigestError) -> String {
        guard let digestPlugin = readyPlugins.first else { throw .unavailable }
        let request = DevicePluginReplyDigestRequest(
            id: UUID().uuidString, task: task, reply: reply, language: language())
        let result = await withCheckedContinuation { continuation in
            pending[request.id] = Pending(pluginID: digestPlugin, continuation: continuation)
            let linkServer = self.linkServer
            let timeout = responseTimeout
            Task { [weak self] in
                let sent = await linkServer.sendReplyDigestRequest(request, to: digestPlugin)
                if !sent { self?.resolve(request.id, with: .failure(.unavailable)) }
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resolve(request.id, with: .failure(.noResponse))
            }
        }
        return try result.get()
    }

    private func handle(_ event: DevicePluginReplyDigestEvent) {
        switch event {
        case .connectionReset(let pluginID):
            // Readiness on a new connection (including a supersede) must be declared again.
            withdraw(pluginID)
        case .ready(let pluginID):
            if readyPlugins.first == pluginID {
                // The digest plugin's settings changed: start over.
                advanceGeneration()
            } else if readyPlugins.contains(pluginID) {
                return
            } else {
                readyPlugins.append(pluginID)
                if readyPlugins.count == 1 {
                    advanceGeneration()
                } else {
                    log("Reply digest plugin ignored plugin=\(pluginID) current=\(readyPlugins[0])")
                }
            }
        case .unavailable(let pluginID, let reason):
            log("Reply digest plugin unavailable plugin=\(pluginID) reason=\(reason)")
            withdraw(pluginID)
        case .result(let pluginID, let requestID, let text):
            guard pending[requestID]?.pluginID == pluginID else { return }
            let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            resolve(requestID, with: isBlank ? .failure(.emptyResult) : .success(text))
        case .failed(let pluginID, let requestID, let error):
            guard pending[requestID]?.pluginID == pluginID else { return }
            resolve(requestID, with: .failure(error))
        }
    }

    /// The plugin loses its standing; if it is the digest plugin, in-flight requests are discarded and the next ready plugin takes over.
    private func withdraw(_ pluginID: String) {
        guard let index = readyPlugins.firstIndex(of: pluginID) else { return }
        readyPlugins.remove(at: index)
        guard index == 0 else { return }
        for (id, entry) in pending where entry.pluginID == pluginID {
            resolve(id, with: .failure(.unavailable))
        }
        if readyPlugins.isEmpty {
            generation = nil
            onGenerationChanged?()
        } else {
            advanceGeneration()
        }
    }

    private func advanceGeneration() {
        lastGeneration += 1
        generation = lastGeneration
        onGenerationChanged?()
    }

    private func resolve(_ requestID: String, with result: Result<String, AgentReplyDigestError>) {
        guard let entry = pending.removeValue(forKey: requestID) else { return }
        entry.continuation.resume(returning: result)
    }
}
