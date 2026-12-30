import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Hook health inspector — read manifest + provider config + relay binary → report drift.
///
/// Read-only, does not repair (repair is the coordinator's job). Detects: missing managed hook, stale command (relay/socket
/// path drift), missing relay binary, provider not installed. Idempotent.
public enum HookHealthInspector {

    public struct Report: Sendable, Equatable {
        public struct ProviderHealth: Sendable, Equatable {
            public let provider: String
            public let status: Status
            public init(provider: String, status: Status) {
                self.provider = provider
                self.status = status
            }
        }
        public enum Status: Sendable, Equatable {
            case healthy
            case drift(DriftDetail)
            case providerNotInstalled
            /// The provider's CLI is not on this machine (its config directory does not exist; the directory is created by the CLI's first run):
            /// a missing CLI is a normal by-design state, not drift — it triggers no self-heal and counts
            /// no consecutive failures; once the directory appears the bootstrap branch installs automatically.
            case providerNotPresent
        }
        public struct DriftDetail: Sendable, Equatable {
            public let missingEvents: [String]
            public let staleCommand: Bool
            public let relayBinaryMissing: Bool
            public init(missingEvents: [String], staleCommand: Bool, relayBinaryMissing: Bool) {
                self.missingEvents = missingEvents
                self.staleCommand = staleCommand
                self.relayBinaryMissing = relayBinaryMissing
            }
        }
        public let entries: [ProviderHealth]
        public init(entries: [ProviderHealth]) { self.entries = entries }
    }

    public static func inspect(
        manifest: HookManifestJournal.Manifest,
        fileManager: FileManager = .default
    ) -> Report {
        let entries = manifest.entries.map { entry -> Report.ProviderHealth in
            let marker = "# slashvibe-\(entry.provider)-managed"
            var relayBinaryMissing = false
            var missingEvents: [String] = []
            var staleCommand = false

            // 1. Does the relay binary exist?
            if !fileManager.fileExists(atPath: entry.relayPath) {
                relayBinaryMissing = true
            }

            // 2. Does the provider config file exist?
            guard fileManager.fileExists(atPath: entry.configPath),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: entry.configPath)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let hooks = root["hooks"] as? [String: Any] else {
                // Config missing or parse failed: provider not installed, or config corrupted (reported as providerNotInstalled)
                return Report.ProviderHealth(provider: entry.provider, status: .providerNotInstalled)
            }

            // 3/4. Check per managed event
            for eventName in entry.managedEvents {
                let eventHooks = (hooks[eventName] as? [Any]) ?? []
                let managedCommands = managedCommands(in: eventHooks, marker: marker)
                if managedCommands.isEmpty {
                    missingEvents.append(eventName)
                    continue
                }
                // stale command = does not contain the expected relayPath / socketPath / --source <provider>
                for command in managedCommands {
                    if !command.contains(entry.relayPath)
                        || !command.contains(entry.socketPath)
                        || !command.contains("--source \(entry.provider)") {
                        staleCommand = true
                    }
                }
            }

            if relayBinaryMissing || !missingEvents.isEmpty || staleCommand {
                return Report.ProviderHealth(
                    provider: entry.provider,
                    status: .drift(.init(
                        missingEvents: missingEvents,
                        staleCommand: staleCommand,
                        relayBinaryMissing: relayBinaryMissing
                    ))
                )
            }
            return Report.ProviderHealth(provider: entry.provider, status: .healthy)
        }
        return Report(entries: entries)
    }

    /// Extract command strings containing the marker from an event's hook list (works for grouped / flat).
    private static func managedCommands(in entries: [Any], marker: String) -> [String] {
        var commands: [String] = []
        for entry in entries {
            if let group = entry as? [String: Any], let groupHooks = group["hooks"] as? [Any] {
                for hook in groupHooks {
                    if let command = (hook as? [String: Any])?["command"] as? String,
                       command.contains(marker) {
                        commands.append(command)
                    }
                }
            } else if let command = (entry as? [String: Any])?["command"] as? String,
                      command.contains(marker) {
                commands.append(command)
            }
        }
        return commands
    }
}

/// What one maintenance round leaves to present and to count.
public struct HookMaintenance: Sendable {
    public let providers: [String: HookInstaller.ProviderResult]
    /// Providers a patrol could not bring back; two such rounds in a row switch an agent off.
    public let unhealthy: [String]
}

extension HookInstaller {
    /// Inspection and the whole-manifest write share one installer turn with no suspension.
    /// An uninstall queued after the write wins. A revoked pass that arrives later writes nothing.
    public func maintainHooks(
        consentedProviders: Set<String>, startup: Bool, during pass: AgentMonitoringActivation
    ) -> HookMaintenance? {
        guard pass.isValid, !Task.isCancelled else { return nil }
        let initial = startupHealthCheck(consentedProviders: consentedProviders)
        guard startup || !initial.unhealthyProviders.isEmpty else {
            let steady = initial.entries.map { entry in
                let result: ProviderResult = entry.status == .providerNotPresent ? .notPresent : .unchanged
                return (entry.provider, result)
            }
            return HookMaintenance(providers: Dictionary(uniqueKeysWithValues: steady), unhealthy: [])
        }
        guard pass.isValid, !Task.isCancelled else { return nil }
        var results: [String: ProviderResult] = [:]
        do {
            results = try reconcileHealthReport(initial)
        } catch {
            SlashVibeLog.log("hook repair failed: \(Self.logLabel(for: error))", category: .agent, level: startup ? .error : .warning)
        }
        guard pass.isValid, !Task.isCancelled else { return nil }
        // A partial repair requires a fresh inspection.
        let remaining = startupHealthCheck(consentedProviders: consentedProviders).unhealthyProviders
        // The repair also reapplies entries to agents found in place, and a refusal there leaves their hooks working: it is
        // logged, and the agent is not reported as failed.
        for (provider, result) in results {
            if case .failed = result, !remaining.contains(provider) { results[provider] = .unchanged }
        }
        // Only patrols count failures. What the user has to settle in Codex's config is no failed repair: the switch stays on,
        // and the round after they do reads as healthy again.
        let unhealthy = startup ? [] : remaining.filter { provider in
            guard case .failed(let error as InstallError)? = results[provider] else { return true }
            return !error.isForTheUserToSettleInCodex
        }
        return HookMaintenance(providers: results, unhealthy: unhealthy)
    }
}

private extension HookHealthInspector.Report {
    var unhealthyProviders: [String] {
        entries.compactMap { entry in
            switch entry.status {
            case .healthy, .providerNotPresent: nil
            case .drift, .providerNotInstalled: entry.provider
            }
        }
    }
}
