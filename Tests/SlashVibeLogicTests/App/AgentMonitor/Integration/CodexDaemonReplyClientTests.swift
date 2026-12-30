import Darwin
import Foundation
import SlashVibeApplication
import SlashVibeDomain
@testable import SlashVibeInfrastructure
import Testing

/// Loopback verification of `CodexDaemonReplyClient` against a real Unix socket: a fake of the daemon's control socket
/// runs the WebSocket handshake and exchanges RPC frames with the client, on shapes captured from a real daemon.
@Suite struct CodexDaemonReplyClientTests {

    @Test(.bug(id: "docs/pitfalls/codex-cli-daemon-ownership.md",
               "an early handshake makes the terminal identify itself as SlashVibe and hides its approval"))
    func discoveryDoesNotInitializeADaemonBeforeItOwnsARollout() async throws {
        let daemon = FakeCodexDaemon(behavior: .answers)
        try daemon.start()
        defer { daemon.stop() }
        let client = CodexDaemonReplyClient(socketPath: daemon.path)
        #expect(await client.activeTerminals(heldBy: [getpid() + 1]).isEmpty)
        #expect(daemon.calls.isEmpty)
        let active = await client.activeTerminals(heldBy: [getpid()])
        #expect(active == ["/tmp/rollout-a.jsonl": "thread-a"])
        #expect(daemon.calls.map(\.method) == ["initialize", "thread/loaded/list", "thread/read", "thread/read"])
        #expect(daemon.calls.first?.params.contains(#""name":"slashvibe""#) == true)
    }

    @Test func aTerminalRequestCanOnlyBeAnsweredOnceOnItsOwnConnection() async throws {
        let daemon = FakeCodexDaemon(behavior: .answers)
        try daemon.start()
        defer { daemon.stop() }
        let client = CodexDaemonApprovals(daemon: CodexDaemonReplyClient(socketPath: daemon.path))
        let events = NativeEventCollector()
        let task = Task {
            for await event in client.approvalEvents { await events.append(event) }
        }
        defer { task.cancel() }
        await client.followApprovals(conversationID: "thread-a")
        try #require(await eventuallyHolds("the terminal's pending command appears") {
            await events.latestRequests().count == 1
        })
        let current = try #require(await events.latestRequests().first?.route)
        #expect(current.requestID == .int(0))
        let expired = CodexIPCApprovalRoute(
            conversationID: current.conversationID, requestID: current.requestID, method: .command, epoch: "old")
        await #expect(throws: CodexIPCApprovalError.unavailable) {
            try await client.submitApproval(route: expired, decision: .approve)
        }
        try await client.submitApproval(route: current, decision: .deny)
        try #require(await eventuallyHolds("the server's resolution removes the approval") {
            await events.latestRequests().isEmpty
        })
        await #expect(throws: CodexIPCApprovalError.unavailable) {
            try await client.submitApproval(route: current, decision: .approve)
        }
        await client.unfollowApprovals(conversationID: "thread-a")
        #expect(daemon.calls.filter { $0.method == "response" }.map(\.params) == [#"{"decision":"decline"}"#])
    }

    /// design/agents/codex-contracts.md "Questions and approvals": the terminal answers while SlashVibe's connection is
    /// down. A failed read, a thread the daemon has not loaded, or an active one without its flags says nothing about the
    /// request.
    @Test(.bug(id: "codex-daemon-answer-lost-in-outage",
               "a terminal answer during a dropped connection left the card waiting until the turn ended"),
          arguments: [FakeCodexDaemon.ThreadState.unreadable, .notLoaded, .activeWithoutFlags])
    func anAnswerLostInAnOutageStopsWaitingOnceTheThreadReadsAsSettled(unknown: FakeCodexDaemon.ThreadState) async throws {
        let daemon = FakeCodexDaemon(behavior: .answers)
        try daemon.start()
        defer { daemon.stop() }
        let terminal = try await SharedTerminal(daemon: daemon)
        let reads = daemon.reads

        daemon.drop(thenReporting: unknown)
        try #require(await eventuallyHolds("the watch reads the thread again, twice") { daemon.reads >= reads + 2 })
        #expect(await terminal.status == .needsApproval)

        daemon.report(.answered)
        _ = await eventuallyHolds("the card goes back to working") { await terminal.status == .working }
        await terminal.ingress.shutdown()
    }

    @Test(.bug(id: "codex-activation-approval",
               "a terminal approval answered during a pause stays on the card after monitoring resumes"))
    func aTerminalAnswerDuringAMonitoringPauseClearsWhenTheWatchResumes() async throws {
        let daemon = FakeCodexDaemon(behavior: .answers)
        try daemon.start()
        defer { daemon.stop() }
        let terminal = try await SharedTerminal(daemon: daemon)
        await terminal.ingress.deactivate()
        #expect(await terminal.status == .needsApproval)
        let reads = daemon.reads
        daemon.report(.answered)
        await terminal.ingress.activate()
        try #require(await eventuallyHolds("the new watch reads the answered thread twice") { daemon.reads >= reads + 2 })
        _ = await eventuallyHolds("the same active turn returns to working") { await terminal.status == .working }
        #expect(await terminal.pendingApprovals == 0)
        await terminal.ingress.shutdown()
    }

    @Test func aRequestStillOpenAfterAnOutageKeepsWaiting() async throws {
        let daemon = FakeCodexDaemon(behavior: .answers)
        try daemon.start()
        defer { daemon.stop() }
        let terminal = try await SharedTerminal(daemon: daemon)

        daemon.drop(thenReporting: .waiting)
        // The new connection hears the open request again, with one asked while nothing listened.
        _ = await eventuallyHolds("both requests are pending") { await terminal.pendingApprovals == 2 }

        await terminal.ingress.shutdown()
    }

    /// The rollout can report the command's end while the daemon still asks; only the daemon says the request is over.
    @Test func aTerminalApprovalKeepsWaitingWhenItsCommandEndsInTheRollout() async throws {
        let daemon = FakeCodexDaemon(behavior: .answers)
        try daemon.start()
        defer { daemon.stop() }
        let terminal = try await SharedTerminal(daemon: daemon)

        try await terminal.read(rolloutItem: [
            "type": "function_call", "name": "exec_command", "call_id": "cmd-1", "arguments": #"{"cmd":"ls"}"#])
        try await terminal.read(rolloutItem: ["type": "function_call_output", "call_id": "cmd-1", "output": "ok"])

        #expect(await terminal.status == .needsApproval)
        #expect(await terminal.pendingApprovals == 1)
        await terminal.ingress.shutdown()
    }

    @Test func aReplySteersOnlyTheOriginalTurn() async throws {
        let daemon = FakeCodexDaemon(behavior: .answers)
        try daemon.start()
        defer { daemon.stop() }
        let client = CodexDaemonReplyClient(socketPath: daemon.path)
        let envelope = FakeCodexDaemon.answer

        try await client.steer(threadID: "thread-a", turnID: "turn-1", messageText: envelope)

        #expect(daemon.calls.map(\.method) == ["initialize", "thread/turns/list", "turn/steer"])
        let expected = FakeCodexDaemon.sortedJSON([
            "input": [["text": envelope, "type": "text"]], "threadId": "thread-a", "expectedTurnId": "turn-1"
        ])
        #expect(daemon.calls.last?.params == expected)
    }

    @Test(arguments: ["thread-answered", "thread-new-turn", "thread-ended", "thread-other-question"])
    func staleAnswersNeverStartOrSteerATurn(thread: String) async throws {
        let daemon = FakeCodexDaemon(behavior: .answers)
        try daemon.start()
        defer { daemon.stop() }
        let client = CodexDaemonReplyClient(socketPath: daemon.path)
        await #expect(throws: CodexIPCReplyError.questionUnavailable) {
            try await client.steer(threadID: thread, turnID: "turn-1", messageText: FakeCodexDaemon.answer)
        }
        #expect(daemon.calls.map(\.method) == ["initialize", "thread/turns/list"])
    }

    @Test func aDaemonThatIsNotRunningIsSocketUnavailable() async {
        let client = CodexDaemonReplyClient(
            socketPath: "/tmp/sv-no-daemon-\(UUID().uuidString)/app-server-control.sock"
        )

        await #expect(throws: CodexIPCReplyError.socketUnavailable) {
            try await client.steer(threadID: "thread-a", turnID: "turn-1", messageText: "answer")
        }
    }

    /// What went wrong tells the caller what to do: a rejection is the call's failure, a dropped connection is the
    /// daemon's, silence ends at the timeout, and a server that is not a WebSocket fails the handshake.
    @Test(arguments: [
        (behavior: FakeCodexDaemon.Behavior.rejects, expected: CodexIPCReplyError.submitFailed),
        (behavior: .drops, expected: .connectionLost),
        (behavior: .silent, expected: .submitFailed),
        (behavior: .notAWebSocket, expected: .handshakeFailed),
    ])
    func aDaemonThatFailsIsReportedByWhatWentWrong(
        failure: (behavior: FakeCodexDaemon.Behavior, expected: CodexIPCReplyError)
    ) async throws {
        let (behavior, expected) = failure
        let daemon = FakeCodexDaemon(behavior: behavior)
        try daemon.start()
        defer { daemon.stop() }
        let client = CodexDaemonReplyClient(socketPath: daemon.path, timeout: behavior == .silent ? 0.3 : 5)
        let clock = ContinuousClock()
        let started = clock.now

        await #expect(throws: expected) { try await client.steer(threadID: "thread-a", turnID: "turn-1", messageText: "answer") }

        #expect(clock.now - started < .seconds(3))
    }
}

/// The daemon's control socket as a WebSocket server with one scripted behavior, recording the calls the client made.
final class FakeCodexDaemon: @unchecked Sendable {

    static let answer = CodexAsyncQuestionParser.envelopeText([.init(
        questionKey: CodexAsyncQuestionParser.questionKey(messageItemID: "call-a", index: 0),
        question: "Project?", answer: "Alpha"
    )])

    enum Behavior: Sendable {
        /// Answers as the daemon does, sending a notification and a ping before each answer.
        case answers
        /// Answers `initialize`, then rejects every call as the daemon rejects an unknown turn.
        case rejects
        /// Answers `initialize`, then ends the connection.
        case drops
        /// Answers `initialize`, then says nothing.
        case silent
        /// Answers the upgrade with a plain HTTP error.
        case notAWebSocket
    }

    /// What `thread/read` says about `thread-a`.
    enum ThreadState: Sendable {
        /// Waiting on an approval.
        case waiting
        /// Running on after the terminal answered.
        case answered
        /// Active, with a status that carries no flags.
        case activeWithoutFlags
        /// Not loaded by the daemon.
        case notLoaded
        /// The read is rejected.
        case unreadable
    }

    struct Call: Equatable {
        let method: String
        /// The call's parameters as JSON with sorted keys.
        let params: String
    }

    enum Failure: Error {
        case start(String)
    }

    let path: String
    private let behavior: Behavior
    private let lock = NSLock()
    private var recorded: [Call] = []
    private var listener: Int32 = -1
    private var state = ThreadState.waiting
    private var connection: Int32 = -1

    init(behavior: Behavior) {
        self.behavior = behavior
        // A Unix socket path is limited to 104 bytes, shorter than the system temporary directory plus a UUID.
        let directory = URL(fileURLWithPath: "/tmp/codexd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("c.sock").path
    }

    var calls: [Call] {
        lock.withLock { recorded }
    }

    var reads: Int {
        calls.filter { $0.method == "thread/read" }.count
    }

    func report(_ newState: ThreadState) {
        lock.withLock { state = newState }
    }

    /// Ends the open connection, with `thread-a` reading as `newState` from then on.
    func drop(thenReporting newState: ThreadState) {
        lock.withLock {
            state = newState
            if connection >= 0 { shutdown(connection, SHUT_RDWR) }
        }
    }

    func start() throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.start("socket") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        _ = path.withCString { strncpy(&address.sun_path.0, $0, capacity - 1) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw Failure.start("bind or listen")
        }
        listener = fd
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    func stop() {
        if listener >= 0 {
            close(listener)
            listener = -1
        }
        unlink(path)
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }

    private func acceptLoop() {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 { return }
            serve(client)
        }
    }

    private func serve(_ fd: Int32) {
        lock.withLock { connection = fd }
        defer {
            lock.withLock { connection = -1 }
            close(fd)
        }
        let endOfHead = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var head = Data()
        while !head.suffix(4).elementsEqual(endOfHead), read(fd, into: &head) {}
        guard !head.isEmpty else { return }
        guard behavior != .notAWebSocket,
              String(decoding: head, as: UTF8.self).contains("Upgrade: websocket")
        else {
            write(fd, Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8))
            return
        }
        write(fd, Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".utf8))
        while let frame = readFrame(fd) {
            guard frame.opcode == 0x1,
                  let message = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                  let id = message["id"] else { continue }
            if let result = message["result"], id as? Int == 0 {
                record(Call(method: "response", params: Self.sortedJSON(result)))
                send(fd, opcode: 0x1, text: #"{"method":"serverRequest/resolved","params":{"threadId":"thread-a","requestId":0}}"#)
                continue
            }
            guard let method = message["method"] as? String else { continue }
            record(Call(method: method, params: Self.sortedJSON(message["params"] ?? [:])))
            switch (behavior, method) {
            case (_, "initialize"):
                reply(fd, id: id, result: ["codexHome": "/tmp/codex-home"])
            case (.silent, _):
                // Connected and listening, and never answering.
                while readFrame(fd) != nil {}
                return
            case (.drops, _):
                return
            case (.rejects, _):
                reply(fd, id: id, error: "no active turn to steer")
            case (.answers, "thread/loaded/list"):
                send(fd, opcode: 0x1, text: #"{"jsonrpc":"2.0","method":"thread/status/changed","params":{}}"#)
                send(fd, opcode: 0x9)
                reply(fd, id: id, result: ["data": ["thread-a", "thread-b"], "nextCursor": NSNull()])
            case (.answers, "thread/read"):
                let threadID = (message["params"] as? [String: Any])?["threadId"] as? String ?? ""
                var status: [String: Any] = ["type": "idle", "activeFlags": [String]()]
                if threadID == "thread-a" {
                    switch lock.withLock({ state }) {
                    case .waiting: status = ["type": "active", "activeFlags": ["waitingOnApproval"]]
                    case .answered: status = ["type": "active", "activeFlags": [String]()]
                    case .activeWithoutFlags: status = ["type": "active"]
                    case .notLoaded: status = ["type": "notLoaded"]
                    case .unreadable:
                        reply(fd, id: id, error: "thread not found")
                        continue
                    }
                }
                reply(fd, id: id, result: ["thread": [
                    "id": threadID, "originator": "codex-tui", "path": "/tmp/rollout-a.jsonl", "status": status
                ]])
            case (.answers, "thread/resume"):
                // Every resume replays the open request; a later one also carries a second.
                for request in 0..<(calls.filter { $0.method == method }.count > 1 ? 2 : 1) {
                    send(fd, opcode: 0x1, text: Self.sortedJSON([
                        "method": "item/commandExecution/requestApproval", "id": request,
                        "params": ["threadId": "thread-a", "turnId": "turn-1", "itemId": "cmd-\(request + 1)",
                                   "command": "printf SVAX", "availableDecisions": ["accept", "cancel"]]
                    ]))
                }
                reply(fd, id: id, result: ["thread": ["id": "thread-a"]])
            case (.answers, "thread/turns/list"):
                let thread = (message["params"] as? [String: Any])?["threadId"] as? String
                var items: [[String: Any]] = [[
                    "id": thread == "thread-other-question" ? "call-b" : "call-a",
                    "type": "agentMessage", "questions": [["title": "Project?"]]
                ]]
                if thread == "thread-answered" {
                    items.append(["id": "reply", "type": "userMessage", "content": [["text": Self.answer]]])
                }
                let turn: [String: Any] = [
                    "id": thread == "thread-new-turn" ? "turn-2" : "turn-1",
                    "status": thread == "thread-ended" ? "completed" : "inProgress", "items": items
                ]
                reply(fd, id: id, result: ["data": [turn]])
            case (.answers, "turn/steer"):
                reply(fd, id: id, result: ["turnId": "turn-1"])
            default:
                reply(fd, id: id, error: "unknown method \(method)")
            }
        }
    }

    private func record(_ call: Call) {
        lock.withLock { recorded.append(call) }
    }

    // MARK: - server side of the socket

    /// Reads into `buffer`; false at the end of the stream.
    private func read(_ fd: Int32, into buffer: inout Data) -> Bool {
        var chunk = [UInt8](repeating: 0, count: 4096)
        let count = recv(fd, &chunk, chunk.count, 0)
        guard count > 0 else { return false }
        buffer.append(contentsOf: chunk[0..<count])
        return true
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data()
        while data.count < count {
            var chunk = [UInt8](repeating: 0, count: count - data.count)
            let received = recv(fd, &chunk, chunk.count, 0)
            guard received > 0 else { return nil }
            data.append(contentsOf: chunk[0..<received])
        }
        return data
    }

    /// One frame of the client, whose frames are all masked.
    private func readFrame(_ fd: Int32) -> (opcode: UInt8, payload: Data)? {
        guard let header = readExactly(fd, 2) else { return nil }
        let opcode = header[header.startIndex] & 0x0F
        let masked = header[header.startIndex + 1] & 0x80 != 0
        var length = Int(header[header.startIndex + 1] & 0x7F)
        if length == 126 {
            guard let extra = readExactly(fd, 2) else { return nil }
            length = Int(extra[extra.startIndex]) << 8 | Int(extra[extra.startIndex + 1])
        } else if length == 127 {
            guard let extra = readExactly(fd, 8) else { return nil }
            length = extra.reduce(0) { $0 << 8 | Int($1) }
        }
        let mask = masked ? (readExactly(fd, 4) ?? Data()) : Data()
        guard let payload = readExactly(fd, length) else { return nil }
        let plain = mask.isEmpty ? payload : Data(payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        return (opcode, plain)
    }

    @discardableResult
    private func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }

    private func send(_ fd: Int32, opcode: UInt8, text: String? = nil) {
        let body = Data((text ?? "").utf8)
        var frame = Data([0x80 | opcode])
        if body.count < 126 {
            frame.append(UInt8(body.count))
        } else {
            frame.append(126)
            withUnsafeBytes(of: UInt16(body.count).bigEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(body)
        write(fd, frame)
    }

    private func reply(_ fd: Int32, id: Any, result: [String: Any]) {
        send(fd, opcode: 0x1, text: Self.sortedJSON(["jsonrpc": "2.0", "id": id, "result": result]))
    }

    private func reply(_ fd: Int32, id: Any, error: String) {
        send(fd, opcode: 0x1, text: Self.sortedJSON([
            "jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": error]
        ]))
    }

    static func sortedJSON(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        else { return "<not JSON>" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// `thread-a` as a shared terminal in a running turn, followed through the production watch and ingress; created once
/// the daemon's pending approval has reached the session.
private struct SharedTerminal {
    let coordinator: AgentMonitorCoordinator
    let ingress: CodexDaemonIngress
    private static let sessionID = SessionID(product: .codex, productSessionID: "thread-a")

    init(daemon: FakeCodexDaemon) async throws {
        let approvals = CodexDaemonApprovals(daemon: CodexDaemonReplyClient(socketPath: daemon.path))
        let runtime = AgentWritebackCoordinator(transport: HookTransportSpy(), codexApprovals: approvals)
        coordinator = AgentMonitorCoordinator(
            drainPort: runtime, completionPort: CompletionJumpPortSpy(),
            writebackPort: runtime, jumpPort: CompletionJumpPortSpy())
        let now = Date().addingTimeInterval(-1)
        await coordinator.ingest([
            AgentObservationPayload.session(.started),
            .session(.surface(.daemonCLI)),
            .turn(turnKey: "turn-1", parentTurnKey: nil, observation: .started(TurnStartObservation())),
        ].map {
            AgentObservation(sessionID: Self.sessionID, occurredAt: now, observedAt: now, evidence: .directEvent, payload: $0)
        })
        ingress = CodexDaemonIngress(port: approvals, routeRuntime: runtime)
        await ingress.attach(coordinator)
        await ingress.activate()
        let terminal = self
        try #require(await eventuallyHolds("the terminal's approval reaches the session") {
            await terminal.status == .needsApproval
        })
    }

    /// A `response_item` of the thread's rollout, as the production parser reads it.
    func read(rolloutItem payload: [String: String]) async throws {
        let line = try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": payload])
        await coordinator.ingest(CodexRolloutParser.parse(
            line: String(decoding: line, as: UTF8.self),
            session: CodexRolloutSessionMeta(threadID: "thread-a", cwd: "/tmp", transcriptPath: "/tmp/rollout-a.jsonl"),
            observedAt: Date(), currentTurnKey: "turn-1").observations)
    }

    var status: PresenceStatus? {
        get async { await coordinator.latestSnapshot()?.presences[Self.sessionID]?.status }
    }

    var pendingApprovals: Int? {
        get async { await coordinator.latestSnapshot()?.presences[Self.sessionID]?.inputInbox.pendingApprovals.count }
    }
}

private actor NativeEventCollector {
    var all: [CodexIPCApprovalEvent] = []
    func append(_ event: CodexIPCApprovalEvent) { all.append(event) }
    func latestRequests() -> [CodexIPCPendingApproval] {
        for event in all.reversed() {
            if case .synchronized(_, let requests) = event { return requests }
        }
        return []
    }
}
