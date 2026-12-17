import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Cloud ASR WS session client (`URLSessionWebSocketTask` implementing `SpeechSessionClient`).
/// Events map 1:1 to server text frames; when the connection terminates abnormally it emits an `error(code:"transport")` event and then ends the stream,
/// and the state machine maps it to failure. A `.closed` event means the server wrapped up normally.
actor CloudSpeechSessionClient: SpeechSessionClient {
    let events: AsyncStream<SpeechEvent>

    private let task: URLSessionWebSocketTask
    private let continuation: AsyncStream<SpeechEvent>.Continuation
    /// The sessionId of the opened frame. opened is consumed during the starter's handshake wait and never enters the caller's
    /// event loop, so it is retained at yield time; nil = not yet opened.
    private var openedSessionID: String?

    init(task: URLSessionWebSocketTask) {
        self.task = task
        var captured: AsyncStream<SpeechEvent>.Continuation?
        self.events = AsyncStream { continuation in
            captured = continuation
        }
        self.continuation = captured!
        Task { await self.receiveLoop() }
    }

    func send(pcm: Data) async throws {
        try await task.send(.data(pcm))
    }

    func finalize() async throws {
        try await task.send(.string(#"{"type":"session.finalize"}"#))
    }

    func replaceSceneContext(with context: SceneContextPayload) async throws {
        throw CloudContextError.unsupported
    }

    func sendASRContext(lines: [String]) async throws {
        throw CloudContextError.unsupported
    }

    private enum CloudContextError: Error {
        case unsupported
    }

    func close() async {
        task.cancel(with: .goingAway, reason: nil)
        continuation.finish()
    }

    func serverSessionID() async -> String? {
        openedSessionID
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .data:
                    continue
                case .string(let text):
                    if let event = Self.decode(text) {
                        if case .opened(let sessionID) = event {
                            openedSessionID = sessionID
                        }
                        continuation.yield(event)
                        if event == .closed {
                            return
                        }
                    }
                @unknown default:
                    continue
                }
            } catch {
                if !Task.isCancelled {
                    continuation.yield(.error(
                        code: "transport",
                        message: error.localizedDescription,
                        fatal: true
                    ))
                }
                continuation.finish()
                return
            }
        }
        continuation.finish()
    }

    static func decode(_ text: String) -> SpeechEvent? {
        guard let data = text.data(using: .utf8),
              let frame = try? JSONDecoder().decode(WSFrame.self, from: data)
        else {
            // Server frame parse failure: a contract violation, terminate the session as an internal error.
            return .error(code: "internal", message: "malformed server frame", fatal: true)
        }

        switch frame.type {
        case "opened":
            return .opened(sessionID: frame.sessionId)
        case "speechStarted":
            return .speechStarted
        case "partial":
            return .partial(text: frame.text ?? "")
        case "final":
            return .final(text: frame.text ?? "", secondPass: nil)
        case "utteranceEnded":
            return .utteranceEnded
        case "closed":
            return .closed
        case "error":
            return .error(code: frame.code ?? "", message: frame.message ?? "", fatal: frame.fatal ?? false)
        default:
            // Unknown frame type: forward compatible, ignored.
            return nil
        }
    }
}

private struct WSFrame: Decodable {
    let type: String
    let sessionId: String?
    let text: String?
    let code: String?
    let message: String?
    let fatal: Bool?
}
