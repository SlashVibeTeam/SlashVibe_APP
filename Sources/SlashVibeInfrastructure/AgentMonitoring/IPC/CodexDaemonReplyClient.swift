import Dispatch
import Foundation
import SlashVibeDomain

/// Replies to Codex through its local app-server daemon. The daemon's control socket speaks WebSocket; on it a client
/// initializes and then calls JSON-RPC methods. Probes are short-lived. An approval subscription holds its own
/// connection until the pending requests resolve or the subscription ends.
public final class CodexDaemonReplyClient: CodexDaemonReplyPort, Sendable {

    private let socketPath: String
    private let timeout: TimeInterval

    /// - Parameter timeout: bounds the connect and each wait for the daemon's answer.
    public init(socketPath: String, timeout: TimeInterval = 5) {
        self.socketPath = socketPath
        self.timeout = timeout
    }

    public func steer(threadID: String, turnID: String, messageText: String) async throws(CodexIPCReplyError) {
        try await withSession { (session: inout CodexDaemonSession) throws(CodexIPCReplyError) in
            try session.initialize()
            try session.steer(threadID: threadID, turnID: turnID, text: messageText)
        }
    }

    /// Connects, runs `body` with the socket calls on a queue of their own, and closes the connection whatever happens.
    /// typed throws adaptation: the continuation throws `any Error`; only `CodexIPCReplyError` leaves `run`, and anything
    /// else is narrowed to `.connectionLost`.
    func withSession<T: Sendable>(
        heldBy: Set<pid_t>? = nil,
        _ body: @escaping @Sendable (inout CodexDaemonSession) throws(CodexIPCReplyError) -> T
    ) async throws(CodexIPCReplyError) -> T {
        do {
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [socketPath, timeout] in
                    continuation.resume(with: Result {
                        try Self.run(socketPath: socketPath, timeout: timeout, heldBy: heldBy, body)
                    }.mapError { $0 as? CodexIPCReplyError ?? .connectionLost })
                }
            }
        } catch let error as CodexIPCReplyError {
            throw error
        } catch {
            throw .connectionLost
        }
    }

    private static func run<T: Sendable>(
        socketPath: String,
        timeout: TimeInterval,
        heldBy: Set<pid_t>?,
        _ body: @escaping @Sendable (inout CodexDaemonSession) throws(CodexIPCReplyError) -> T
    ) throws(CodexIPCReplyError) -> T {
        guard let fd = connect(socketPath: socketPath, timeout: timeout) else { throw .socketUnavailable }
        defer { close(fd) }
        // Initializing first can change the originator Codex writes for its own terminal.
        // Do not identify ourselves to a starting daemon before it has opened a rollout.
        if let heldBy {
            guard let peer = LocalSocketPeer.pid(on: fd), heldBy.contains(peer) else { throw .socketUnavailable }
        }
        var session = CodexDaemonSession(socket: WebSocketClientSocket(connectedFD: fd))
        defer { session.close() }
        return try body(&session)
    }

    /// A connect bounded by `timeout`, with the same timeout on every later read and write. nil: nothing listens there.
    private static func connect(socketPath: String, timeout: TimeInterval) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var waiting = timeval(
            tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000)
        )
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &waiting, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &waiting, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard socketPath.utf8.count < capacity else {
            close(fd)
            return nil
        }
        _ = socketPath.withCString { strncpy(&address.sun_path.0, $0, capacity - 1) }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 || errno == EINPROGRESS else {
            close(fd)
            return nil
        }
        if result != 0 {
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let waited = poll(&descriptor, 1, Int32(timeout * 1_000))
            var reason: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &reason, &length)
            guard waited > 0, reason == 0 else {
                close(fd)
                return nil
            }
        }
        // Connected: back to blocking, now bounded by the socket's own timeouts.
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }
}
