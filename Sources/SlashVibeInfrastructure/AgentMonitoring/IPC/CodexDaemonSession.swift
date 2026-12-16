import Foundation
import SlashVibeDomain

/// One JSON-RPC session with the Codex app-server daemon over an open socket: `initialize` first, then calls in order.
/// Messages that carry no matching id — notifications, and requests the server addresses to a client — are passed over.
struct CodexDaemonSession {

    struct ClientInfo: Encodable {
        let name: String
        let title: String
        let version: String
    }

    struct InitializeParams: Encodable {
        let clientInfo: ClientInfo
    }

    struct InitializeResult: Decodable {
        let codexHome: String?
    }

    struct NoParams: Encodable {}

    struct ThreadList: Decodable {
        let data: [String]
    }

    struct TextInput: Encodable {
        let type = "text"
        let text: String
    }

    struct SteerParams: Encodable {
        let threadId: String
        let expectedTurnId: String
        let input: [TextInput]
    }

    struct SteerResult: Decodable {
        let turnId: String
    }

    struct Header: Decodable {
        let id: Int?
        let error: RPCError?
    }

    struct RPCError: Decodable {
        let code: Int
        let message: String
    }

    struct Envelope<Result: Decodable>: Decodable {
        let id: Int?
        let result: Result?
    }

    private struct Request<Params: Encodable>: Encodable {
        let jsonrpc = "2.0"
        let id: Int
        let method: String
        let params: Params
    }

    let socket: WebSocketClientSocket
    private var nextID = 1

    init(socket: WebSocketClientSocket) {
        self.socket = socket
    }

    /// Tells the daemon the session ends.
    func close() {
        socket.sendClose()
    }

    /// The WebSocket upgrade and the `initialize` handshake every client of the daemon starts with.
    mutating func initialize() throws(CodexIPCReplyError) {
        do {
            try socket.handshake()
            let _: InitializeResult = try call(
                "initialize",
                params: InitializeParams(
                    clientInfo: ClientInfo(name: "slashvibe", title: "SlashVibe", version: "1")
                )
            )
            try socket.sendText(#"{"jsonrpc":"2.0","method":"initialized","params":{}}"#)
        } catch {
            throw .handshakeFailed
        }
    }

    /// `thread/loaded/list`: the ids of the threads the daemon holds.
    mutating func loadedThreads() throws(CodexIPCReplyError) -> [String] {
        let list: ThreadList = try call("thread/loaded/list", params: NoParams())
        return list.data
    }

    private struct LatestTurnParams: Encodable {
        let threadId: String
        let limit = 1
        let itemsView = "full"
    }

    private struct TurnPage: Decodable {
        struct Turn: Decodable {
            struct Item: Decodable {
                struct Content: Decodable { let text: String? }
                struct Question: Decodable { let title: String }
                let type: String
                let id: String
                let questions: [Question]?
                let content: [Content]?
                // The type determines the shape of content. Other item families can carry non-text data.
                private enum CodingKeys: CodingKey { case type, id, questions, content }

                init(from decoder: Decoder) throws {
                    let row = try decoder.container(keyedBy: CodingKeys.self)
                    type = try row.decode(String.self, forKey: .type)
                    id = try row.decode(String.self, forKey: .id)
                    questions = type == "agentMessage" ? try row.decodeIfPresent([Question].self, forKey: .questions) : nil
                    content = type == "userMessage" ? try row.decode([Content].self, forKey: .content) : nil
                }
            }
            let id: String
            let status: String
            let items: [Item]
            var openKeys: Set<String> {
                var keys = Set<String>()
                for item in items {
                    for index in (item.questions ?? []).indices {
                        keys.insert(CodexAsyncQuestionParser.questionKey(messageItemID: item.id, index: index))
                    }
                    for part in item.content ?? [] {
                        if let text = part.text, let replies = CodexAsyncQuestionParser.parseEnvelope(text) {
                            keys.subtract(replies.map(\.questionKey))
                        }
                    }
                }
                return keys
            }
        }
        let data: [Turn]
    }

    /// Reject a reply already recorded by the TUI. Codex checks the turn again at delivery
    /// but does not deduplicate two near-simultaneous replies inside the same turn.
    mutating func steer(threadID: String, turnID: String, text: String) throws(CodexIPCReplyError) {
        let page: TurnPage = try call("thread/turns/list", params: LatestTurnParams(threadId: threadID))
        guard let turn = page.data.first, turn.status == "inProgress", turn.id == turnID,
              let replies = CodexAsyncQuestionParser.parseEnvelope(text),
              !replies.isEmpty, Set(replies.map(\.questionKey)).isSubset(of: turn.openKeys) else {
            SlashVibeLog.log("codex daemon: question no longer pending", category: .agent, level: .info)
            throw .questionUnavailable
        }
        let result: SteerResult = try call(
            "turn/steer",
            params: SteerParams(threadId: threadID, expectedTurnId: turnID, input: [TextInput(text: text)])
        )
        guard result.turnId == turnID else { throw .submitFailed }
    }

    mutating func call<Params: Encodable, Result: Decodable>(
        _ method: String, params: Params
    ) throws(CodexIPCReplyError) -> Result {
        let id = nextID
        nextID += 1
        do {
            let request = try JSONEncoder().encode(Request(id: id, method: method, params: params))
            try socket.sendText(String(decoding: request, as: UTF8.self))
            while true {
                let data = Data(try socket.receiveText().utf8)
                guard let header = try? JSONDecoder().decode(Header.self, from: data), header.id == id else { continue }
                if let error = header.error {
                    SlashVibeLog.log(
                        "codex daemon: \(method) rejected: \(error.code) \(error.message)",
                        category: .agent,
                        level: .warning
                    )
                    throw CodexIPCReplyError.submitFailed
                }
                // A result that does not parse into what the method promises is a contract change, not an empty answer.
                guard let envelope = try? JSONDecoder().decode(Envelope<Result>.self, from: data),
                      let result = envelope.result
                else { throw CodexIPCReplyError.submitFailed }
                return result
            }
        } catch let error as CodexIPCReplyError {
            throw error
        } catch WebSocketClientSocket.Failure.timedOut {
            throw .submitFailed
        } catch {
            throw .connectionLost
        }
    }
}
