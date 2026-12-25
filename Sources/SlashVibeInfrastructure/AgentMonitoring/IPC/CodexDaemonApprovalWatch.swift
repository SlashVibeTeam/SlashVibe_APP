import Foundation
import os
import SlashVibeDomain

/// One secondary connection to an already waiting TUI. The terminal remains subscribed.
/// A server request id is meaningful only on the connection that received it.
final class CodexDaemonApprovalWatch: Sendable {
    private struct Submission: Sendable {
        let route: CodexIPCApprovalRoute
        let decision: ApprovalDecision
        let completion: CheckedContinuation<Result<Void, CodexIPCApprovalError>, Never>
    }

    private struct State {
        var stopped = false
        var epoch: String?
        var outgoing: Submission?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let events: AsyncStream<CodexIPCApprovalEvent>.Continuation
    private let id: String
    private let client: CodexDaemonReplyClient

    init(id: String, client: CodexDaemonReplyClient, events: AsyncStream<CodexIPCApprovalEvent>.Continuation) {
        self.id = id
        self.client = client
        self.events = events
    }

    func stop() {
        state.withLock { state in
            state.stopped = true
            state.outgoing?.completion.resume(returning: .failure(.unavailable))
            state.outgoing = nil
        }
    }

    func submit(_ route: CodexIPCApprovalRoute, decision: ApprovalDecision) async throws(CodexIPCApprovalError) {
        let result: Result<Void, CodexIPCApprovalError> = await withCheckedContinuation { continuation in
            state.withLock { state in
                guard !state.stopped, state.epoch == route.epoch, state.outgoing == nil else {
                    continuation.resume(returning: .failure(.unavailable))
                    return
                }
                state.outgoing = Submission(route: route, decision: decision, completion: continuation)
            }
        }
        try result.get()
    }

    func run() async {
        defer { stop() }
        while !Task.isCancelled {
            do {
                // True only for a successful read that says the thread is not waiting; unknown is not that.
                let settled = try await client.withSession {
                    (session: inout CodexDaemonSession) throws(CodexIPCReplyError) -> Bool in
                    try session.initialize()
                    guard let thread = try session.thread(self.id), let waiting = thread.status.waitingOnApproval,
                          !self.state.withLock({ $0.stopped }) else { return false }
                    guard waiting else { return true }
                    guard thread.activePath != nil else { return false }
                    do {
                        try self.listen(session.socket)
                    } catch {
                        SlashVibeLog.log("codex daemon approval stream: \(error)", category: .agent, level: .warning)
                        throw .connectionLost
                    }
                    return false
                }
                // The terminal may have answered while nothing was listening.
                if settled { events.yield(.synchronized(conversationID: id, requests: [])) }
            } catch {
                if !Task.isCancelled {
                    SlashVibeLog.log("codex daemon approval unavailable: \(error)", category: .agent, level: .warning)
                    events.yield(.invalidated(conversationID: id))
                }
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    /// Subscribe only while an approval is pending. Resuming a thread unconditionally could
    /// re-open an idle session or keep a terminal alive after its last real client leaves.
    private func listen(_ socket: WebSocketClientSocket) throws {
        let epoch = "daemon-" + UUID().uuidString
        defer {
            state.withLock { state in
                state.epoch = nil
                state.outgoing?.completion.resume(returning: .failure(.unavailable))
                state.outgoing = nil
            }
        }
        try send(["id": epoch, "method": "thread/resume", "params": ["threadId": id]], to: socket)
        var pending: [CodexIPCRequestID: CodexIPCPendingApproval] = [:]
        var sent: Set<CodexIPCRequestID> = []
        var edits: [String: [String: String]]?
        var published = false
        let deadline = ContinuousClock.now + .seconds(5)
        while !state.withLock({ $0.stopped }) {
            if !published && ContinuousClock.now >= deadline { throw CodexIPCApprovalError.unavailable }
            guard try socket.hasInput(timeoutMilliseconds: 100) else {
                try flush(pending: pending, sent: &sent, to: socket)
                continue
            }
            let data = Data(try socket.receiveText().utf8)
            guard let frame = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CodexIPCApprovalError.unavailable
            }
            if frame["id"] as? String == epoch {
                guard let result = frame["result"] as? [String: Any],
                      let thread = result["thread"] as? [String: Any],
                      thread["id"] as? String == id else { throw CodexIPCApprovalError.unavailable }
                edits = Self.fileTargets(in: thread)
            } else if let params = frame["params"] as? [String: Any], params["threadId"] as? String == id {
                switch frame["method"] as? String {
                case "serverRequest/resolved":
                    guard let key = CodexIPCApprovalParser.requestID(from: params["requestId"]) else {
                        throw CodexIPCApprovalError.unavailable
                    }
                    pending.removeValue(forKey: key)
                case "turn/completed":
                    if let turn = params["turn"] as? [String: Any], let key = turn["id"] as? String {
                        pending = pending.filter { $0.value.turnKey != key }
                    }
                case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
                    guard let request = CodexIPCApprovalParser.parse(frame, conversationID: id, epoch: epoch) else {
                        throw CodexIPCApprovalError.unavailable
                    }
                    guard pending[request.route.requestID] == nil else { throw CodexIPCApprovalError.unavailable }
                    pending[request.route.requestID] = request
                default: continue
                }
            } else { continue }
            if let edits, published || !pending.isEmpty {
                for (key, request) in pending where request.route.method == .file {
                    let paths = edits[request.turnKey]?[request.toolActivityKey]
                    pending[key] = CodexIPCPendingApproval(
                        route: request.route, turnKey: request.turnKey, toolActivityKey: request.toolActivityKey,
                        prompt: ApprovalPrompt(operation: .tool(name: "apply_patch", inputSummary: paths),
                                               reason: request.prompt.reason),
                        responseCapability: paths == nil ? .sourceOnly : request.responseCapability)
                }
                if !published {
                    state.withLock { $0.epoch = epoch }
                    published = true
                    SlashVibeLog.log("codex.daemon.approvalReady", category: .agent, level: .info)
                }
                let requests = pending.values.sorted { $0.route.requestKey < $1.route.requestKey }
                events.yield(.synchronized(conversationID: id, requests: requests))
                if pending.isEmpty {
                    SlashVibeLog.log("codex.daemon.approvalResolved", category: .agent, level: .info)
                    return
                }
            }
        }
    }

    /// The approval's grantRoot can be null. Only the matching in-progress edit identifies the destinations.
    static func fileTargets(in thread: [String: Any]) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for turn in thread["turns"] as? [[String: Any]] ?? [] where turn["status"] as? String == "inProgress" {
            guard let turnID = turn["id"] as? String else { continue }
            for item in turn["items"] as? [[String: Any]] ?? [] where item["type"] as? String == "fileChange" {
                guard item["status"] as? String == "inProgress", let itemID = item["id"] as? String,
                      let changes = item["changes"] as? [[String: Any]], !changes.isEmpty else { continue }
                let paths = changes.compactMap { $0["path"] as? String }
                let summary = paths.joined(separator: ", ")
                guard paths.count == changes.count, paths.allSatisfy({ !$0.isEmpty }),
                      HookText.sanitized(summary) == summary else { continue }
                result[turnID, default: [:]][itemID] = summary
            }
        }
        return result
    }

    /// The socket worker owns reads and writes. Drain already queued native replies before a device decision.
    private func flush(
        pending: [CodexIPCRequestID: CodexIPCPendingApproval],
        sent: inout Set<CodexIPCRequestID>, to socket: WebSocketClientSocket
    ) throws {
        guard let submission = state.withLock({ state in
            defer { state.outgoing = nil }
            return state.outgoing
        }) else { return }
        let key = submission.route.requestID
        guard let request = pending[key], request.route == submission.route,
              request.responseCapability == .writeBack, sent.insert(key).inserted else {
            submission.completion.resume(returning: .failure(.unavailable))
            return
        }
        let wireID: Any
        switch key {
        case .int(let value): wireID = value
        case .string(let value): wireID = value
        }
        do {
            let decision = submission.decision == .approve ? "accept" : "decline"
            try send(["id": wireID, "result": ["decision": decision]], to: socket)
            submission.completion.resume(returning: .success(()))
        } catch {
            submission.completion.resume(returning: .failure(.outcomeUnknown))
            throw error
        }
    }

    private func send(_ message: [String: Any], to socket: WebSocketClientSocket) throws {
        let data = try JSONSerialization.data(withJSONObject: message.merging(["jsonrpc": "2.0"]) { _, v in v })
        try socket.sendText(String(decoding: data, as: UTF8.self))
    }
}
