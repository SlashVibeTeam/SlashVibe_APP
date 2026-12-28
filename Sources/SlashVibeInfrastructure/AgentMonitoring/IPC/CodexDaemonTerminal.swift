import Foundation
import SlashVibeDomain

/// A thread as `thread/read` reports it. Only an active TUI owned by this daemon is an eligible terminal (`activePath`):
/// a thread on disk can belong to a different app-server even when both processes use the same Codex home.
struct CodexDaemonTerminal: Decodable {
    struct Status: Decodable {
        let type: String
        let activeFlags: [String]?

        /// nil: the status does not tell — the daemon has not loaded the thread, failed on it, or left the flags out of
        /// an active status.
        var waitingOnApproval: Bool? {
            switch type {
            case "active": activeFlags.map { $0.contains("waitingOnApproval") }
            case "idle": false
            default: nil
            }
        }
    }

    let id: String
    let originator: String?
    let path: String?
    let status: Status

    var activePath: String? {
        guard originator == "codex-tui", status.type == "active",
              let path, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

extension CodexDaemonSession {
    private struct ThreadParams: Encodable {
        let threadId: String
        let includeTurns = false
    }

    private struct Response: Decodable {
        let thread: CodexDaemonTerminal
    }

    /// `thread/read`; nil when the answer is about another thread.
    mutating func thread(_ id: String) throws(CodexIPCReplyError) -> CodexDaemonTerminal? {
        let response: Response = try call("thread/read", params: ThreadParams(threadId: id))
        return response.thread.id == id ? response.thread : nil
    }
}

extension CodexDaemonReplyClient {
    func activeTerminals(heldBy: Set<pid_t>) async -> [String: String] {
        guard !heldBy.isEmpty else { return [:] }
        do {
            return try await withSession(heldBy: heldBy) { (session: inout CodexDaemonSession) throws(CodexIPCReplyError) in
                try session.initialize()
                var terminals: [String: String] = [:]
                for id in try session.loadedThreads() {
                    if let path = try session.thread(id)?.activePath { terminals[path] = id }
                }
                return terminals
            }
        } catch {
            if error != .socketUnavailable {
                SlashVibeLog.log("codex daemon discovery: \(error)", category: .agent, level: .warning)
            }
            return [:]
        }
    }
}
