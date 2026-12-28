import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Opens `/app/v1/speech/ws` (Bearer + 401 automatic refresh retry), sends `session.start`,
/// and returns a usable session client after `opened`. Transport connection is bounded by `connectTimeout` (2.5s,
/// no retry at the deadline); the wait before opened is bounded by the `handshakeTimeout` passed in with each `start`
/// (same source as caps, delivered by the server).
public struct CloudSpeechSessionStarter: SpeechSessionStarter {
    private let endpoint: URL
    private let authenticatedSession: AuthenticatedURLSession
    private let urlSession: URLSession
    /// Transport-layer connection budget: send does not return until the WS upgrade (TCP+TLS+HTTP 101) completes, so this serves as the
    /// observable boundary of the connection; at the deadline it is judged a dead end, with no retry. The wait before opened is covered separately by start's
    /// handshakeTimeout (server side is slow, including connecting to the ASR upstream).
    /// docs/modules/VoiceInput/capture-settlement.md"Timeout budget".
    private let connectTimeout: Duration
    private let allowsHotWords: @Sendable () -> Bool

    public init(
        endpoint: URL,
        authenticatedSession: AuthenticatedURLSession,
        urlSession: URLSession = .shared,
        connectTimeout: Duration = .milliseconds(2500),
        allowsHotWords: @escaping @Sendable () -> Bool = { true }
    ) {
        self.endpoint = endpoint
        self.authenticatedSession = authenticatedSession
        self.urlSession = urlSession
        self.connectTimeout = connectTimeout
        self.allowsHotWords = allowsHotWords
    }

    public func start(_ request: SpeechSessionRequest, handshakeTimeout: Duration) async throws -> any SpeechSessionClient {
        let client = try await openAndSendStart(request, context: nil)
        return try await waitForOpened(client, handshakeTimeout: handshakeTimeout)
    }

    public func start(_ request: SpeechSessionRequest, handshakeTimeout: Duration, context: SpeechStartContext) async throws -> any SpeechSessionClient {
        let client = try await openAndSendStart(request, context: context)
        return try await waitForOpened(client, handshakeTimeout: handshakeTimeout)
    }

    private func openAndSendStart(_ request: SpeechSessionRequest, context: SpeechStartContext?) async throws -> CloudSpeechSessionClient {
        let webSocketTask: URLSessionWebSocketTask
        do {
            var captured: URLSessionWebSocketTask?
            try await authenticatedSession.openWebSocketHandshake(
                url: endpoint,
                urlSession: urlSession,
                onOpen: {
                    context?.transportReady()
                }
            ) { handshakeRequest, handshakeSession in
                let task = handshakeSession.webSocketTask(with: handshakeRequest)
                task.resume()
                captured = task
            }
            guard let task = captured else {
                throw SpeechSessionStartError.connectionLost
            }
            webSocketTask = task
        } catch let error as AuthTokenError {
            // Auth domain errors are not folded into connectionFailed; the runner maps them to the sign-in prompt or an internal refresh failure
            throw error
        } catch {
            // Keep the transport-layer root cause (HTTP status / CFNetwork error) before folding, otherwise only a generic connectionFailed remains
            SlashVibeLog.log(
                "speech ws handshake failed: \(error.localizedDescription)",
                category: .voice,
                level: .error
            )
            throw SpeechSessionStartError.connectionFailed
        }

        do {
            var first = request
            if let context { first.asrContext = try await context.resolve() }
            try Task.checkCancellation()
            if !allowsHotWords() { first.hotWords = [] }
            let frame = try Self.startFrame(for: first)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await webSocketTask.send(.string(frame)) }
                group.addTask {
                    try await Task.sleep(for: connectTimeout)
                    throw SpeechSessionStartError.connectionFailed
                }
                defer { group.cancelAll() }
                try await group.next()
            }
            return CloudSpeechSessionClient(task: webSocketTask)
        } catch let error as SpeechSessionStartError {
            webSocketTask.cancel(with: .abnormalClosure, reason: nil)
            SlashVibeLog.log(
                "speech ws connect timed out after \(connectTimeout)",
                category: .voice,
                level: .error
            )
            throw error
        } catch {
            webSocketTask.cancel(with: .abnormalClosure, reason: nil)
            throw SpeechSessionStartError.internalError
        }
    }

    private func waitForOpened(_ client: CloudSpeechSessionClient, handshakeTimeout: Duration) async throws -> any SpeechSessionClient {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await event in client.events {
                        switch event {
                        case .opened(_):
                            return
                        case .error(let code, let message, _):
                            throw Self.mapStartError(code: code, message: message)
                        case .closed, .partial, .final, .polishDone(_, _, _, _), .speechStarted, .utteranceEnded:
                            throw SpeechSessionStartError.closedBeforeOpened
                        }
                    }
                    throw SpeechSessionStartError.connectionLost
                }
                group.addTask {
                    try await Task.sleep(for: handshakeTimeout)
                    await client.close()
                    throw SpeechSessionStartError.handshakeTimeout
                }

                defer { group.cancelAll() }
                do {
                    try await group.next()
                } catch {
                    await client.close()
                    throw error
                }
                return client
            }
        } onCancel: {
            Task { await client.close() }
        }
    }

    private static func mapStartError(code: String, message: String) -> SpeechSessionStartError {
        switch code {
        case "transport":
            return .connectionFailed
        case "internal":
            return .internalError
        default:
            return .server(code: code, message: message)
        }
    }

    static func startFrame(for request: SpeechSessionRequest) throws -> String {
        let payload = StartFramePayload(
            model: request.model,
            sampleRate: request.sampleRate,
            language: request.language,
            hotWords: request.hotWords,
            smartCleanup: request.smartCleanup,
            asrContext: request.language == nil ? nil : request.asrContext
        )
        let data = try JSONEncoder().encode(payload)
        guard let string = String(data: data, encoding: .utf8) else {
            throw SpeechSessionStartError.internalError
        }
        return string
    }
}

private struct StartFramePayload: Encodable {
    let type: String = "session.start"
    let model: String
    let sampleRate: Int
    let language: String?
    let hotWords: [String]
    let smartCleanup: Bool
    let asrContext: String?
}
