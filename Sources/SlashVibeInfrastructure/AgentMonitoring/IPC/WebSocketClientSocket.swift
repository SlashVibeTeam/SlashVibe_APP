import Foundation
import Security

/// A WebSocket client over one connected POSIX socket. Its calls block for at most the socket's timeouts, so a server
/// that falls silent ends the call instead of the thread making it. Used for one session and then closed.
final class WebSocketClientSocket {

    enum Failure: Error, Equatable {
        /// The server answered the upgrade with something other than 101. Only the status code is kept: the rest of the
        /// status line is the peer's own text. nil: the answer carried no status code.
        case handshakeRejected(status: Int?)
        /// No bytes arrived, or none could be written, within the socket's timeout.
        case timedOut
        /// The server closed the connection, with a close frame or by ending the stream.
        case peerClosed
        case writeFailed
    }

    private let fd: Int32
    private var incoming: [UInt8] = []
    private var fragments = Data()

    /// The descriptor stays the caller's to close, once: a second close could hit whatever the process reused it for.
    init(connectedFD fd: Int32) {
        self.fd = fd
    }

    /// The HTTP upgrade that turns the connection into a WebSocket. The bytes after the server's headers belong to frames.
    func handshake() throws {
        var key = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, key.count, &key)
        guard status == errSecSuccess else { throw Failure.writeFailed }
        try write(Data((
            "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Key: \(Data(key).base64EncodedString())\r\nSec-WebSocket-Version: 13\r\n\r\n"
        ).utf8))
        let length: Int = try {
            while true {
                if let length = Self.headLength(in: incoming) { return length }
                try fill()
            }
        }()
        let head = String(decoding: incoming[0 ..< length], as: UTF8.self)
        incoming.removeFirst(length)
        let statusLine = head.split(separator: "\r\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard statusLine.hasPrefix("HTTP/1.1 101") else {
            throw Failure.handshakeRejected(status: statusLine.split(separator: " ").dropFirst().first.flatMap { Int($0) })
        }
    }

    /// The number of bytes through the blank line that ends the server's headers.
    private static func headLength(in bytes: [UInt8]) -> Int? {
        let blankLine: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A]
        guard bytes.count >= 4 else { return nil }
        for index in 0 ... bytes.count - 4 where Array(bytes[index ..< index + 4]) == blankLine {
            return index + 4
        }
        return nil
    }

    func sendText(_ text: String) throws {
        try write(WebSocketFrame.client(opcode: WebSocketFrame.Opcode.text, payload: Data(text.utf8)))
    }

    /// Poll only between messages. Partial frames and fragmented messages keep the socket's I/O deadline.
    func hasInput(timeoutMilliseconds: Int32) throws -> Bool {
        if !incoming.isEmpty { return true }
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = poll(&descriptor, 1, timeoutMilliseconds)
        if result < 0 && errno != EINTR { throw Failure.peerClosed }
        return result > 0
    }

    /// The next complete text message. A ping is answered, a pong is dropped, and a message that spans frames is assembled.
    func receiveText() throws -> String {
        while true {
            guard let frame = try WebSocketFrame.take(from: &incoming) else {
                try fill()
                continue
            }
            switch frame.opcode {
            case WebSocketFrame.Opcode.ping:
                try write(WebSocketFrame.client(opcode: WebSocketFrame.Opcode.pong, payload: frame.payload))
            case WebSocketFrame.Opcode.pong:
                continue
            case WebSocketFrame.Opcode.close:
                throw Failure.peerClosed
            case WebSocketFrame.Opcode.text, WebSocketFrame.Opcode.binary:
                guard fragments.isEmpty else { throw WebSocketFrame.Failure.malformed("a data frame inside a message") }
                fragments = frame.payload
            case WebSocketFrame.Opcode.continuation:
                guard !fragments.isEmpty else { throw WebSocketFrame.Failure.malformed("a continuation without a message") }
                fragments.append(frame.payload)
            default:
                throw WebSocketFrame.Failure.malformed("opcode \(frame.opcode)")
            }
            guard fragments.count <= WebSocketFrame.maxMessageBytes else {
                throw WebSocketFrame.Failure.malformed("a message above \(WebSocketFrame.maxMessageBytes) bytes")
            }
            if frame.isFinal, frame.opcode != WebSocketFrame.Opcode.ping {
                let message = fragments
                fragments = Data()
                guard let text = String(data: message, encoding: .utf8) else {
                    throw WebSocketFrame.Failure.malformed("a text message that is not UTF-8")
                }
                return text
            }
        }
    }

    /// Tells the server the connection ends; the result is not waited for.
    func sendClose() {
        try? write(WebSocketFrame.client(opcode: WebSocketFrame.Opcode.close, payload: Data()))
    }

    private func fill() throws {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let count = recv(fd, &chunk, chunk.count, 0)
        if count > 0 {
            incoming.append(contentsOf: chunk[0..<count])
            return
        }
        if count == 0 { throw Failure.peerClosed }
        switch errno {
        case EAGAIN: throw Failure.timedOut
        case EINTR: return
        default: throw Failure.peerClosed
        }
    }

    private func write(_ data: Data) throws {
        var offset = 0
        try data.withUnsafeBytes { raw in
            while offset < raw.count {
                let sent = send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if sent > 0 {
                    offset += sent
                    continue
                }
                switch errno {
                case EINTR: continue
                case EAGAIN: throw Failure.timedOut
                case EPIPE, ECONNRESET: throw Failure.peerClosed
                default: throw Failure.writeFailed
                }
            }
        }
    }
}
