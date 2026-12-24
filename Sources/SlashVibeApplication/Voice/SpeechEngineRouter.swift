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
}

/// Forwards between SlashVibe Cloud and the speech recognition plugin according to settings. Each `load` / `start` reads the settings fresh:
/// changing settings during recording does not affect a session already started, and takes effect for the next dictation.
public struct SpeechEngineRouter: SpeechSessionStarter, SpeechCapabilitiesSource {
    private let cloud: SpeechEngineRoute
    private let plugin: @Sendable (String) -> SpeechEngineRoute
    private let engine: @Sendable () -> SpeechEngine

    public init(
        cloud: SpeechEngineRoute,
        plugin: @escaping @Sendable (String) -> SpeechEngineRoute,
        engine: @escaping @Sendable () -> SpeechEngine
    ) {
        self.cloud = cloud
        self.plugin = plugin
        self.engine = engine
    }

    public func load() async throws -> SpeechCapabilities {
        try await currentRoute().capabilities.load()
    }

    public func invalidate() async {
        await cloud.capabilities.invalidate()
    }

    public func start(_ request: SpeechSessionRequest, handshakeTimeout: Duration) async throws -> any SpeechSessionClient {
        let route = currentRoute()
        return try await reloadingRejectedCapabilities(of: route) {
            try await route.starter.start(request, handshakeTimeout: handshakeTimeout)
        }
    }

    public func start(_ request: SpeechSessionRequest, handshakeTimeout: Duration, context: SpeechStartContext) async throws -> any SpeechSessionClient {
        switch engine() {
        case .slashVibeCloud:
            try await reloadingRejectedCapabilities(of: cloud) {
                try await cloud.starter.start(request, handshakeTimeout: handshakeTimeout, context: context)
            }
        case .plugin(let id):
            try await plugin(id).starter.start(request, handshakeTimeout: handshakeTimeout)
        }
    }

    /// A request built from cached capabilities can carry a value the server no longer accepts, such as a model or a language.
    /// After a rejection with one of these codes the next attempt reads them again. This one still fails; nothing reconnects by itself.
    private static let capabilitiesRejectionCodes: Set<String> = ["WS_REFRESH_CAPABILITIES", "WS_CONFIG_INVALID"]

    private func reloadingRejectedCapabilities(
        of route: SpeechEngineRoute, _ start: () async throws -> any SpeechSessionClient
    ) async throws -> any SpeechSessionClient {
        do {
            return try await start()
        } catch let error as SpeechSessionStartError {
            if case .server(let code, _) = error, Self.capabilitiesRejectionCodes.contains(code) {
                await route.capabilities.invalidate()
            }
            throw error
        }
    }

    private func currentRoute() -> SpeechEngineRoute {
        switch engine() {
        case .slashVibeCloud: cloud
        case .plugin(let id): plugin(id)
        }
    }
}
