import Foundation
import SlashVibeDomain

/// One recognition path: a session factory + its accompanying capability source.
public struct SpeechEngineRoute: Sendable {
    public let starter: any SpeechSessionStarter
    public let capabilities: any SpeechCapabilitiesSource

    public init(starter: any SpeechSessionStarter, capabilities: any SpeechCapabilitiesSource) {
        self.starter = starter
        self.capabilities = capabilities
    }

    /// A rejected cached configuration is refreshed on the next attempt only.
    func start(_ request: SpeechSessionRequest, handshakeTimeout: Duration,
               context: SpeechStartContext? = nil) async throws -> any SpeechSessionClient {
        do {
            if let context {
                return try await starter.start(request, handshakeTimeout: handshakeTimeout, context: context)
            }
            return try await starter.start(request, handshakeTimeout: handshakeTimeout)
        } catch let error as SpeechSessionStartError {
            if case .server(let code, _) = error, ["WS_REFRESH_CAPABILITIES", "WS_CONFIG_INVALID"].contains(code) {
                await capabilities.invalidate()
            }
            throw error
        }
    }
}

/// Resolve once from the same settings that authorize the recording and its context.
public struct SpeechEngineRouter: Sendable {
    private let cloud: SpeechEngineRoute
    private let plugin: @Sendable (String, VoiceInputSettings) -> SpeechEngineRoute

    public init(cloud: SpeechEngineRoute, plugin: @escaping @Sendable (String, VoiceInputSettings) -> SpeechEngineRoute) {
        self.cloud = cloud
        self.plugin = plugin
    }

    func route(for settings: VoiceInputSettings) -> SpeechEngineRoute {
        switch settings.speechEngine {
        case .slashVibeCloud: cloud
        case .plugin(let id): plugin(id, settings)
        }
    }
}
