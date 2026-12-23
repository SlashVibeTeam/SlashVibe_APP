import Foundation
import SlashVibeDomain

/// Capability discovery client (`GET /app/v1/speech/capabilities`), 15min TTL lazily loaded cache.
public actor SpeechCapabilitiesClient: SpeechCapabilitiesSource {
    private let endpoint: URL
    private let authenticatedSession: AuthenticatedURLSession
    private let ttl: Duration
    /// caps network budget (on cache miss): fails at the deadline, without waiting for the URLSession default timeout (about 60s).
    /// docs/modules/VoiceInput/capture-settlement.md"Timeout budget".
    private let fetchTimeout: Duration
    private var cache: (value: SpeechCapabilities, loadedAt: Date)?

    public init(
        endpoint: URL,
        authenticatedSession: AuthenticatedURLSession,
        ttl: Duration = .seconds(15 * 60),
        fetchTimeout: Duration = .seconds(3)
    ) {
        self.endpoint = endpoint
        self.authenticatedSession = authenticatedSession
        self.ttl = ttl
        self.fetchTimeout = fetchTimeout
    }

    public func load() async throws -> SpeechCapabilities {
        if let cache, cache.loadedAt.age < ttl {
            return cache.value
        }
        let value = try await fetch()
        cache = (value, Date())
        return value
    }

    /// Clears the cache; the next `load()` is forced to hit the network. Idempotent, does not trigger a fetch.
    public func invalidate() async {
        cache = nil
    }

    private func fetch() async throws -> SpeechCapabilities {
        var request = try await authenticatedSession.authorizedRequest(url: endpoint)
        // The auth request phase (which may include token refresh) does not count against the budget; the budget only covers the caps response round trip.
        request.timeoutInterval = TimeInterval(fetchTimeout.components.seconds)
        let (data, response) = try await authenticatedSession.data(for: request)

        guard (200..<300).contains(response.statusCode) else {
            if let errorBody = try? JSONDecoder().decode(ErrorResponseBody.self, from: data) {
                throw SpeechCapabilitiesError.server(code: errorBody.code, message: errorBody.message)
            }
            throw SpeechCapabilitiesError.invalidResponse
        }

        do {
            let response = try JSONDecoder().decode(CapabilitiesResponseBody.self, from: data)
            guard !response.asrProviders.isEmpty, response.asrProviders.allSatisfy({
                !$0.languages.isEmpty && !$0.models.isEmpty && !$0.sampleRates.isEmpty
            }) else { throw SpeechCapabilitiesError.invalidResponse }
            return response.toDomain()
        } catch {
            throw SpeechCapabilitiesError.invalidResponse
        }
    }
}

private extension Date {
    var age: Duration {
        Duration.seconds(timeIntervalSinceNow.magnitude)
    }
}

private struct CapabilitiesResponseBody: Decodable {
    let asrProviders: [ASRProviderBody]
    let timeouts: TimeoutsBody

    func toDomain() -> SpeechCapabilities {
        SpeechCapabilities(
            asrProviders: asrProviders.map(\.toDomain),
            polishProviders: [],
            timeouts: timeouts.toDomain
        )
    }
}

private struct ASRProviderBody: Decodable {
    let name: String
    let models: [String]
    let languages: [String]
    let contextLanguages: [String]?
    let maxContextChars: Int?
    let maxHotWords: Int
    let maxHotWordItemChars: Int
    let maxHotWordChars: Int
    let sampleRates: [Int]
    let maxSessionSeconds: Int

    var toDomain: ASRProviderCapability {
        var provider = ASRProviderCapability(
            name: name,
            models: models,
            languages: languages,
            maxHotWords: maxHotWords,
            maxHotWordItemChars: maxHotWordItemChars,
            maxHotWordChars: maxHotWordChars,
            sampleRates: sampleRates,
            maxSessionSeconds: maxSessionSeconds
        )
        provider.contextLanguages = contextLanguages ?? []
        provider.maxContextChars = maxContextChars ?? 0
        return provider
    }
}

private struct TimeoutsBody: Decodable {
    let handshakeMs: Int
    let firstAudioMs: Int
    let audioIdleMs: Int
    let noSpeechMs: Int
    let maxSessionMs: Int
    let finalizeSettleMs: Int

    var toDomain: SpeechTimeouts {
        SpeechTimeouts(
            handshake: .milliseconds(handshakeMs),
            firstAudio: .milliseconds(firstAudioMs),
            audioIdle: .milliseconds(audioIdleMs),
            noSpeech: .milliseconds(noSpeechMs),
            maxSession: .milliseconds(maxSessionMs),
            finalizeSettle: .milliseconds(finalizeSettleMs),
            polish: .zero
        )
    }
}

private struct ErrorResponseBody: Decodable {
    let code: String
    let message: String
}
