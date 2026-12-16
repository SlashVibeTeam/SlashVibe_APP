import Darwin
import Foundation

public enum LoopbackRedirectError: Error, Equatable, Sendable {
    case portInUse(UInt16)
    case listenerFailed(String)
    case timedOut
    case cancelled
}

/// The query of one request received on the callback address.
public struct LoopbackRedirectCallback: Equatable, Sendable {
    public let queryItems: [URLQueryItem]

    public init(queryItems: [URLQueryItem]) {
        self.queryItems = queryItems
    }

    public func value(_ name: String) -> String? {
        let matches = queryItems.filter { $0.name == name }
        return matches.count == 1 ? matches[0].value : nil
    }
}

/// One-shot local callback listener (RFC 8252 §7.3 loopback redirect): binds a port on `127.0.0.1`,
/// stops listening immediately after the first GET that hits the callback path; a timeout or cancellation also stops it immediately. Other paths get 404 and it keeps waiting.
/// The listener does not know whether state matches or whether the token was obtained: the connection of that callback is held without an answer,
/// and the browser is redirected only after the caller has processed the result.
public final class LoopbackRedirectListener: @unchecked Sendable {
    public let port: UInt16
    public let path: String
    public let redirectURI: URL

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ai.slashvibe.auth.loopback")
    private static let queueKey = DispatchSpecificKey<Void>()
    private let socketClosed = DispatchSemaphore(value: 0)
    private var source: DispatchSourceRead?
    private var continuation: CheckedContinuation<LoopbackRedirectCallback, Error>?
    private var outcome: Result<LoopbackRedirectCallback, LoopbackRedirectError>?
    /// The result is handed over only after the socket is really closed: when the caller gets the result the port is already released and can be bound again immediately.
    private var isSocketClosed = false
    private var isAwaited = false
    private var pendingClient: Int32?

    private init(fd: Int32, port: UInt16, path: String) {
        self.port = port
        self.path = path
        guard let uri = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            preconditionFailure("Invalid loopback redirect path: \(path)")
        }
        self.redirectURI = uri
        queue.setSpecific(key: Self.queueKey, value: ())
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending(listenFD: fd) }
        // The fd can only be closed after the dispatch source is cancelled; hand over the result after closing.
        let socketClosed = socketClosed
        source.setCancelHandler { [weak self] in
            Darwin.close(fd)
            self?.socketDidClose()
            socketClosed.signal()
        }
        self.source = source
        source.resume()
    }

    deinit {
        source?.cancel()
        if let pendingClient { Darwin.close(pendingClient) }
    }

    /// Binds the port and starts listening. Throws ``LoopbackRedirectError/portInUse(_:)`` when the port is occupied.
    public static func bind(port: UInt16, path: String) throws -> LoopbackRedirectListener {
        precondition(path.hasPrefix("/"), "Loopback redirect path must start with /")
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LoopbackRedirectError.listenerFailed(Self.errnoDescription()) }
        // SO_REUSEADDR only lets through the TIME_WAIT left by the previous sign-in; when an active listener already exists on the same address, bind still reports EADDRINUSE.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            if code == EADDRINUSE { throw LoopbackRedirectError.portInUse(port) }
            throw LoopbackRedirectError.listenerFailed(String(cString: strerror(code)))
        }
        guard listen(fd, 8) == 0, fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            let reason = Self.errnoDescription()
            Darwin.close(fd)
            throw LoopbackRedirectError.listenerFailed(reason)
        }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &size)
            }
        }
        guard result == 0 else {
            let reason = Self.errnoDescription()
            Darwin.close(fd)
            throw LoopbackRedirectError.listenerFailed(reason)
        }
        return LoopbackRedirectListener(fd: fd, port: UInt16(bigEndian: address.sin_port), path: path)
    }

    /// Waits for the first callback. Can only wait once; a timeout or task cancellation closes the listener.
    public func nextCallback(timeout: Duration) async throws -> LoopbackRedirectCallback {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<LoopbackRedirectCallback, Error>) in
                lock.lock()
                if isAwaited {
                    lock.unlock()
                    continuation.resume(throwing: LoopbackRedirectError.listenerFailed("callback already awaited"))
                    return
                }
                isAwaited = true
                if let outcome, isSocketClosed {
                    lock.unlock()
                    continuation.resume(with: outcome.mapError { $0 as Error })
                    return
                }
                self.continuation = continuation
                lock.unlock()
                let components = timeout.components
                let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
                queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                    self?.finish(.failure(.timedOut))
                }
            }
        } onCancel: {
            finish(.failure(.cancelled))
        }
    }

    /// Closes the listener; the callback being waited for ends with ``LoopbackRedirectError/cancelled``, and callback connections not yet answered are dropped directly.
    /// When called outside the listener queue, the port is already released before it returns.
    public func close() {
        let cancelled = finish(.failure(.cancelled))
        if cancelled, DispatchQueue.getSpecific(key: Self.queueKey) == nil {
            socketClosed.wait()
        }
        if let pending = takePendingClient() { Darwin.close(pending) }
    }

    func redirect(to url: URL) {
        guard let pending = takePendingClient() else { return }
        Self.write(pending, status: "303 See Other", location: url)
        Darwin.close(pending)
    }

    private func takePendingClient() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        let pending = pendingClient
        pendingClient = nil
        return pending
    }

    /// Returns whether this call triggered the socket close.
    @discardableResult
    private func finish(_ result: Result<LoopbackRedirectCallback, LoopbackRedirectError>) -> Bool {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return false
        }
        outcome = result
        let source = self.source
        self.source = nil
        lock.unlock()
        source?.cancel()
        return source != nil
    }

    private func socketDidClose() {
        lock.lock()
        isSocketClosed = true
        let continuation = self.continuation
        self.continuation = nil
        let outcome = self.outcome
        lock.unlock()
        if let continuation, let outcome {
            continuation.resume(with: outcome.mapError { $0 as Error })
        }
    }

    private func acceptPending(listenFD: Int32) {
        while true {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            handle(client: client)
            lock.lock()
            let done = outcome != nil
            lock.unlock()
            if done { return }
        }
    }

    private func handle(client: Int32) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let flags = fcntl(client, F_GETFL)
        _ = fcntl(client, F_SETFL, flags & ~O_NONBLOCK)

        guard let request = Self.readRequestHead(client) else {
            Darwin.close(client)
            return
        }
        let parts = request.line.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/"),
              request.hosts == ["127.0.0.1:\(port)"],
              let components = URLComponents(string: "http://127.0.0.1\(parts[1])"),
              components.percentEncodedPath == path, components.fragment == nil else {
            Self.write(client, status: "404 Not Found")
            Darwin.close(client)
            return
        }
        lock.lock()
        pendingClient = client
        lock.unlock()
        finish(.success(LoopbackRedirectCallback(queryItems: components.queryItems ?? [])))
    }

    /// Reads until the end of the request headers (blank line).
    private static func readRequestHead(_ fd: Int32) -> (line: String, hosts: [String])? {
        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 1024)
        while buffer.count < 16 * 1024 {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[0..<count])
            if let text = String(bytes: buffer, encoding: .utf8), text.contains("\r\n\r\n") { break }
        }
        guard let text = String(bytes: buffer, encoding: .utf8) else { return nil }
        guard let end = text.range(of: "\r\n\r\n") else { return nil }
        let lines = String(text[..<end.lowerBound]).components(separatedBy: "\r\n")
        guard let line = lines.first, !line.isEmpty else { return nil }
        let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
            .map { String($0.dropFirst(5)).trimmingCharacters(in: .whitespaces) }
        return (line, hosts)
    }

    private static func write(_ fd: Int32, status: String, location: URL? = nil) {
        var head = "HTTP/1.1 \(status)\r\n"
        if let location { head += "Location: \(location.absoluteString)\r\n" }
        head += "Referrer-Policy: no-referrer\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        let data = Data(head.utf8)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { return }
                offset += written
            }
        }
    }

    private static func errnoDescription() -> String {
        String(cString: strerror(errno))
    }
}
