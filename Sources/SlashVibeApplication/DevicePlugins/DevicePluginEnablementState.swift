import Foundation

/// Runtime source of truth for plugin enablement state: the ids of disabled plugins; a plugin not on the list is enabled.
/// There is only this one copy of the enablement state in memory: assets and config are the sole writer (it changes only after a successful write to disk), and orchestration and
/// process management read it synchronously via `DevicePluginAssetCoordinator.isEnabled`, keeping no copies of their own.
/// Uses a lock instead of actor isolation: process management reads it in the synchronous section of transitions and phase derivation and cannot wait for an actor hop.
final class DevicePluginEnablementState: @unchecked Sendable {
    private let lock = NSLock()
    private var disabledPluginIDs: Set<String> = []
    // On-demand adapters run outside the resident process supervisor. Each installation
    // has a distinct grant so re-enabling the same ID never reopens an old audio stream.
    private var speechGrants: [String: UUID] = [:]

    func registerSpeechPlugin(_ id: String) {
        lock.withLock { speechGrants[id] = UUID() }
    }

    func revokeSpeechPlugin(_ id: String) {
        lock.withLock { speechGrants[id] = nil }
    }

    func revokeAllSpeechPlugins() {
        lock.withLock { speechGrants.removeAll() }
    }

    func speechAccess(for id: String) -> @Sendable () -> Bool {
        guard let grant = lock.withLock({ disabledPluginIDs.contains(id) ? nil : speechGrants[id] }) else {
            return { false }
        }
        return { [self] in lock.withLock { speechGrants[id] == grant } }
    }

    var disabled: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return disabledPluginIDs
    }

    func isDisabled(_ pluginID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return disabledPluginIDs.contains(pluginID)
    }

    func replace(with pluginIDs: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        for id in pluginIDs.subtracting(disabledPluginIDs) where speechGrants[id] != nil {
            speechGrants[id] = UUID()
        }
        disabledPluginIDs = pluginIDs
    }
}
