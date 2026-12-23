import Foundation
import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeInfrastructure
import SlashVibeDomain

private final class CapsMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var capturedTimeoutInterval: TimeInterval?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("SpeechCapabilitiesClient", .serialized)
struct SpeechCapabilitiesClientTests {
    @Test
    func recognitionWithoutSeparatePolishCanStartImmediately() async throws {
        let caps = try await loadCapabilities(body: """
            {"asrProviders":[{"name":"slashvibe-cloud","models":["default"],"languages":["en","ja","ko"],"maxHotWords":500,
            "contextLanguages":["en","JA-JP","fr"],"maxContextChars":120,
            "maxHotWordItemChars":30,"maxHotWordChars":10000,"sampleRates":[16000],"maxSessionSeconds":300}],
            "timeouts":{"handshakeMs":10000,"firstAudioMs":10000,"audioIdleMs":8000,"noSpeechMs":10000,
            "maxSessionMs":300000,"finalizeSettleMs":15000}}
            """)
        var settings = VoiceInputSettings(polishEnabled: true, language: "ja", sampleRate: 16_000)
        settings.asrModel = "retired-route"
        let request = try SpeechSessionRequestBuilder.makeRequest(
            caps: caps, settings: settings, hotWords: [], sceneContext: nil
        )
        let data = Data(try CloudSpeechSessionStarter.startFrame(for: request).utf8)
        let frame = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(frame["model"] as? String == "default")
        #expect(caps.asrProviders.first?.contextLimit(for: "en-US") == 120)
        #expect(caps.asrProviders.first?.contextLimit(for: "ja") == 120)
        #expect(caps.asrProviders.first?.contextLimit(for: "ko-KR") == nil)
        #expect(caps.asrProviders.first?.contextLimit(for: "fr") == nil)
        #expect(caps.asrProviders.first?.contextLimit(for: nil) == nil)
        #expect(caps.polishProviders.isEmpty)
        #expect(caps.timeouts.polish == .zero)
        #expect(caps.asrProviders.first?.languages == ["en", "ja", "ko"])
    }

    private static let liveQASBody = """
        {"asrProviders":[{"name":"asr-alpha","models":["alpha-rt"],"languages":["zh","en"],"maxHotWords":500,"maxHotWordItemChars":30,"maxHotWordChars":10000,"sampleRates":[16000,48000,44100],"maxSessionSeconds":300},{"name":"asr-bravo","models":["bravo-rt"],"languages":["zh","en"],"maxHotWords":500,"maxHotWordItemChars":30,"maxHotWordChars":0,"sampleRates":[16000,48000,44100],"maxSessionSeconds":300}],"timeouts":{"handshakeMs":10000,"firstAudioMs":10000,"audioIdleMs":8000,"noSpeechMs":10000,"maxSessionMs":300000,"finalizeSettleMs":15000}}
        """

    /// Old-shape response body missing the hot-word triple-limit fields: rejected as a contract violation, no silent fallback.
    private static let staleBodyMissingHotWordLimits = """
        {"asrProviders":[{"name":"asr-alpha","models":["alpha-rt"],"languages":["zh","en"],"maxHotWords":500,"sampleRates":[16000],"maxSessionSeconds":300}],"timeouts":{"handshakeMs":10000,"firstAudioMs":10000,"audioIdleMs":8000,"noSpeechMs":10000,"maxSessionMs":300000,"finalizeSettleMs":15000}}
        """

    @Test
    func decodesCamelCaseServerBodyIntoDomainCapabilities() async throws {
        let caps = try await loadCapabilities(body: Self.liveQASBody)

        #expect(caps.asrProviders.map(\.name) == [TestFixtures.Fake.asrProviderName, TestFixtures.Fake.asrProviderNameB])
        #expect(caps.asrProviders.first?.models == [TestFixtures.Fake.asrModelName])
        #expect(caps.asrProviders.first?.contextLimit(for: "zh") == nil)
        #expect(caps.asrProviders.first?.maxHotWords == 500)
        #expect(caps.asrProviders.first?.maxHotWordItemChars == 30)
        #expect(caps.asrProviders.first?.maxHotWordChars == 10_000)
        #expect(caps.asrProviders.last?.maxHotWordChars == 0)   // asr-bravo: 0 = unlimited
        #expect(caps.asrProviders.first?.sampleRates == [16_000, 48_000, 44_100])
        #expect(caps.asrProviders.first?.maxSessionSeconds == 300)
        #expect(caps.timeouts.handshake == .seconds(10))
        #expect(caps.timeouts.audioIdle == .seconds(8))
        #expect(caps.timeouts.maxSession == .seconds(300))
        #expect(caps.timeouts.finalizeSettle == .seconds(15))
    }

    @Test
    func emptyProviderOrLanguageListCannotResolveACloudDefault() async throws {
        for body in [
            Self.liveQASBody.replacingOccurrences(of: #"["zh","en"]"#, with: "[]"),
            Self.liveQASBody.replacingOccurrences(of: #""asrProviders":[{"#, with: #""asrProviders":[],"ignored":[{"#)
        ] {
            await #expect(throws: SpeechCapabilitiesError.invalidResponse) {
                try await loadCapabilities(body: body)
            }
        }
    }

    @Test
    func staleBodyMissingHotWordLimitsIsRejected() async throws {
        do {
            _ = try await loadCapabilities(body: Self.staleBodyMissingHotWordLimits)
            Issue.record("expected invalidResponse for stale body")
        } catch let error as SpeechCapabilitiesError {
            guard case .invalidResponse = error else {
                Issue.record("expected .invalidResponse, got \(error)")
                return
            }
        }
    }

    @Test
    func fetchCarriesNetworkBudgetAsRequestTimeout() async throws {
        CapsMockURLProtocol.capturedTimeoutInterval = nil
        CapsMockURLProtocol.handler = { request in
            CapsMockURLProtocol.capturedTimeoutInterval = request.timeoutInterval
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(Self.liveQASBody.utf8))
        }
        defer {
            CapsMockURLProtocol.handler = nil
            CapsMockURLProtocol.capturedTimeoutInterval = nil
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CapsMockURLProtocol.self]
        let client = SpeechCapabilitiesClient(
            endpoint: TestFixtures.capabilitiesURL,
            authenticatedSession: AuthenticatedURLSession(
                accessTokenProvider: MockAuthTokenSource(token: "caps-test"),
                session: URLSession(configuration: configuration)
            )
        )

        _ = try await client.load()

        // The network budget on a cache miss lands on the request (fails at the deadline, does not wait for URLSession's default ~60s)
        #expect(CapsMockURLProtocol.capturedTimeoutInterval == 3)
    }

    private func loadCapabilities(body: String) async throws -> SpeechCapabilities {
        CapsMockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(body.utf8))
        }
        defer { CapsMockURLProtocol.handler = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CapsMockURLProtocol.self]
        let client = SpeechCapabilitiesClient(
            endpoint: TestFixtures.capabilitiesURL,
            authenticatedSession: AuthenticatedURLSession(
                accessTokenProvider: MockAuthTokenSource(token: "caps-test"),
                session: URLSession(configuration: configuration)
            )
        )
        return try await client.load()
    }

    @Test
    func serverErrorBodyMapsToServerError() async throws {
        CapsMockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 401,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(#"{"code":"AUTH_TOKEN_INVALID","message":"invalid access token"}"#.utf8))
        }
        defer { CapsMockURLProtocol.handler = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CapsMockURLProtocol.self]
        let client = SpeechCapabilitiesClient(
            endpoint: TestFixtures.capabilitiesURL,
            authenticatedSession: AuthenticatedURLSession(
                accessTokenProvider: MockAuthTokenSource(token: "caps-test"),
                session: URLSession(configuration: configuration)
            )
        )

        do {
            _ = try await client.load()
            Issue.record("expected server error")
        } catch let error as SpeechCapabilitiesError {
            guard case .server(let code, _) = error else {
                Issue.record("expected .server, got \(error)")
                return
            }
            #expect(code == "AUTH_TOKEN_INVALID")
        }
    }
}
