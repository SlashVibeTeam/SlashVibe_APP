import Foundation
import SlashVibeDeviceProtocols

/// Hook install orchestration: chains `RelayBinaryDeployer` (deploy) → `HookConfigInstaller` (install) → backup → `HookManifestJournal`; supports per-provider
/// install / uninstall (the two-switch model of onboarding and the settings page), and at launch runs
/// `HookHealthInspector` (health check) → drift repair for providers that have **consented to integration**.
///
/// Serial actor: install / uninstall / healthCheck are mutually exclusive to avoid file-system races. Each configuration file
/// has a rolling backup and a kept original next to it (`HookConfigBackup`). The manifest is SlashVibe's self-record.
///
/// Consent model: install happens only after the user explicitly turns on a provider switch; startup reconcile also covers only
/// consented providers. A configuration file that exists but cannot be read, and a Codex `config.toml` that is not UTF-8 or sets
/// `features` outside a `[features]` table, is never replaced: the install fails with `configUnreadable` and the file is left as
/// it is. A Codex `hooks.json` that is not valid JSON is backed up and replaced. The `hooks = true` feature flag (Codex `config.toml`)
/// is written idempotently, never as a duplicate TOML key (`CodexHooksFeatureFlag`); when the user explicitly sets
/// `hooks = false`, do not silently overwrite, report `userDisabledCodexHooks` for the UI to present.
public actor HookInstaller {

    /// Install spec of a single provider.
    public struct ProviderSpec: Sendable, Equatable {
        public let provider: String        // "claude" | "codex" | "opencode"
        /// grouped: provider config file; pluginFiles: plugin directory (`<config root>/plugins/<directory>`).
        public let configPath: String
        public let socketPath: String
        public let managedEvents: [ManagedHookEvent]
        public let format: HookProviderConfigFormat
        /// Path of the config file that additionally needs the feature flag ensured (e.g. Codex `config.toml`).
        public let featureFlagPath: String?
        /// Whether to write Codex hook trust entries after install (one-click trust).
        public let managesHookTrust: Bool
        /// Dedicated socket for Claude statusLine usage integration; shares install/uninstall and the consent lifecycle with hooks.
        public let statusLineSocketPath: String?
        /// File templates, ownership marker and extra placeholders for the pluginFiles form (relay / socket paths are substituted by this actor).
        public let pluginFiles: [HookPluginFile]
        public let pluginMarker: String?
        public let pluginSubstitutions: [String: String]

        public init(provider: String, configPath: String, socketPath: String,
                    managedEvents: [ManagedHookEvent], format: HookProviderConfigFormat,
                    featureFlagPath: String? = nil, managesHookTrust: Bool = false,
                    statusLineSocketPath: String? = nil,
                    pluginFiles: [HookPluginFile] = [], pluginMarker: String? = nil,
                    pluginSubstitutions: [String: String] = [:]) {
            precondition(
                (format == .pluginFiles) == (!pluginFiles.isEmpty && pluginMarker != nil),
                "pluginFiles format requires plugin files and a marker, and only that format carries them"
            )
            self.provider = provider
            self.configPath = configPath
            self.socketPath = socketPath
            self.managedEvents = managedEvents
            self.format = format
            self.featureFlagPath = featureFlagPath
            self.managesHookTrust = managesHookTrust
            self.statusLineSocketPath = statusLineSocketPath
            self.pluginFiles = pluginFiles
            self.pluginMarker = pluginMarker
            self.pluginSubstitutions = pluginSubstitutions
        }

        /// Name of the "managed entry" in the manifest and drift report: a hook event name or a plugin file name.
        var managedItemNames: [String] {
            format == .pluginFiles ? pluginFiles.map(\.name) : managedEvents.map(\.eventName)
        }
    }

    /// Install failure (switch bounces back, inline red text in the UI).
    public enum InstallError: Error, Equatable {
        case providerNotFound
        /// The user explicitly wrote `hooks = false` in config.toml: do not silently overwrite, tell the user to remove it themselves.
        case userDisabledCodexHooks
        /// A user file with the same name occupies the plugin directory: do not overwrite, do not write partially (inline red text tells the user to handle it).
        case pluginFileConflict([String])
        /// A configuration file exists but cannot be read (permissions, I/O) or merged into (not UTF-8 text,
        /// `features` set outside a table). It is left byte for byte as it is: replacing it would lose the user's settings.
        case configUnreadable(path: String, reason: String)
        /// A copy of a configuration file (`HookConfigBackup`) could not be written next to `<path>`, or the backup that may
        /// hold its original could not be read, so the file was left unchanged.
        case backupFailed(path: String, reason: String)
        /// A configuration file could not be changed, for example a link into a read-only store.
        case configUnwritable(path: String, reason: String)
    }

    /// What a reconcile did for each provider it covered, for the caller to present: the reason of a failed install, and the
    /// Codex trust state of a provider in place.
    public struct ReconcileResult: Sendable {
        public enum ProviderResult: Sendable {
            /// In place, installed this round or already healthy. `trustPending` is set when the provider manages Codex trust
            /// and its trust entries could not be written.
            case connected(trustPending: CodexTrustPendingReason?)
            /// The CLI is not installed: nothing was written.
            case notPresent
            /// The install failed with this error; no manifest entry was written, and the next round tries again.
            case failed(any Error)
        }

        public let providers: [String: ProviderResult]

        public init(providers: [String: ProviderResult]) {
            self.providers = providers
        }
    }

    /// Install result. A trust-step failure after hooks are installed is not treated as an install failure: config is in place, trust is pending
    /// (the UI shows an amber "Confirm trust in Codex" row and does not bounce the switch back).
    public struct InstallOutcome: Sendable, Equatable {
        public let trustPendingReason: CodexTrustPendingReason?

        public static let trusted = InstallOutcome(trustPendingReason: nil)

        public init(trustPendingReason: CodexTrustPendingReason?) {
            self.trustPendingReason = trustPendingReason
        }
    }

    private let relayBundledURL: URL
    private let relayDestinationURL: URL
    private let manifestURL: URL
    private let providers: [ProviderSpec]
    private let slashvibeVersion: String
    private let fileManager: FileManager
    /// `codex --version` output probe (test injection; nil = use real PATH probing).
    private let codexVersionProbe: (@Sendable () -> String?)?

    public init(
        relayBundledURL: URL,
        relayDestinationURL: URL,
        manifestURL: URL,
        providers: [ProviderSpec],
        slashvibeVersion: String,
        fileManager: FileManager = .default,
        codexVersionProbe: (@Sendable () -> String?)? = nil
    ) {
        self.relayBundledURL = relayBundledURL
        self.relayDestinationURL = relayDestinationURL
        self.manifestURL = manifestURL
        self.providers = providers
        self.slashvibeVersion = slashvibeVersion
        self.fileManager = fileManager
        self.codexVersionProbe = codexVersionProbe
    }

    // MARK: - startup health check (covers only consented providers)

    /// `HookManifestJournal` load → `HookHealthInspector` inspect → return report, covering only `consentedProviders`.
    ///
    /// A provider present in the spec but absent from the manifest (newly integrated / manifest trimmed) reports full drift:
    /// inspect iterates only manifest entries, and without this step a new provider would be forever invisible to existing installs.
    public func startupHealthCheck(consentedProviders: Set<String>) async -> HookHealthInspector.Report {
        let consentedSpecs = providers.filter { consentedProviders.contains($0.provider) }
        guard !consentedSpecs.isEmpty else {
            return HookHealthInspector.Report(entries: [])
        }
        guard let manifest = HookManifestJournal.load(url: manifestURL, fileManager: fileManager) else {
            // No manifest = first install or cleared → all consented providers are treated as drift
            return allMissingReport(specs: consentedSpecs)
        }
        // Plugin-file form does not go through hooks JSON patrol; compare the rendered result byte by byte.
        let pluginSpecs = providers.filter { $0.format == .pluginFiles }
        let pluginProviders = Set(pluginSpecs.map(\.provider))
        let hookManifest = HookManifestJournal.Manifest(
            version: manifest.version,
            slashvibeVersion: manifest.slashvibeVersion,
            installedAt: manifest.installedAt,
            entries: manifest.entries.filter { !pluginProviders.contains($0.provider) }
        )
        let pluginHealth = pluginSpecs
            .filter { spec in manifest.entries.contains { $0.provider == spec.provider } }
            .map(pluginFilesHealth)
        let report = HookHealthInspector.Report(
            entries: HookHealthInspector.inspect(manifest: hookManifest, fileManager: fileManager).entries + pluginHealth
        )
        // Trust pending (recorded in the manifest): a by-design degraded state where the version gate blocks and trust cannot be written,
        // waiting for the user to upgrade / retry; do not patrol it as drift — repair cannot succeed and the consecutive-failure count would only
        // drive monitoring into an auto-off loop. Pending is refreshed by trust reassertion in install / retry / reconcile,
        // and verification resumes on success.
        let trustPendingProviders = Set(
            manifest.entries.compactMap { $0.trustPendingReason != nil ? $0.provider : nil }
        )
        let consentedEntries = report.entries.filter { consentedProviders.contains($0.provider) }.map { health in
            guard let spec = consentedSpecs.first(where: { $0.provider == health.provider })
            else { return health }
            // CLI not installed: whatever the manifest recorded, report "CLI not installed" — it takes no part in self-heal or failure counting.
            guard providerConfigDirExists(spec) else {
                return HookHealthInspector.Report.ProviderHealth(
                    provider: health.provider, status: .providerNotPresent
                )
            }
            guard case .healthy = health.status else { return health }
            if let socketPath = spec.statusLineSocketPath,
               !ClaudeStatusLineConfig.isInstalled(
                existingData: try? readConfig(at: spec.configPath),
                relayPath: relayDestinationURL.path, socketPath: socketPath
               ) {
                return HookHealthInspector.Report.ProviderHealth(
                    provider: health.provider,
                    status: .drift(.init(missingEvents: ["statusLine"], staleCommand: true, relayBinaryMissing: false))
                )
            }
            // Codex trust drift (hooks.json in place, config.toml missing an entry with a matching hash) and
            // hooks drift both go through drift → the reconcile reinstall branch (reinstall includes trust write-back).
            // Hooks turned off in config.toml are drift too: Codex runs none of them however complete hooks.json is, and the
            // reinstall refuses with `userDisabledCodexHooks`, which gives the user the reason. A pending trust does not exempt them.
            let hooksTurnedOff = CodexHooksFeatureFlag.isTurnedOff(in: spec.featureFlagPath.flatMap { try? readConfig(at: $0) })
            if hooksTurnedOff || (spec.managesHookTrust && !trustPendingProviders.contains(health.provider)
                && hasMissingCodexTrust(spec: spec)) {
                return HookHealthInspector.Report.ProviderHealth(
                    provider: health.provider,
                    status: .drift(.init(missingEvents: [hooksTurnedOff ? "codexHooksFlag" : "codexTrust"], staleCommand: false, relayBinaryMissing: false))
                )
            }
            return health
        }
        let reportedProviders = Set(consentedEntries.map(\.provider))
        let unreported = consentedSpecs.filter { !reportedProviders.contains($0.provider) }
        guard !unreported.isEmpty else {
            return HookHealthInspector.Report(entries: consentedEntries)
        }
        let relayMissing = !fileManager.fileExists(atPath: relayDestinationURL.path)
        let bootstrap = unreported.map { spec in
            HookHealthInspector.Report.ProviderHealth(
                provider: spec.provider,
                status: providerConfigDirExists(spec)
                    ? .drift(.init(
                        missingEvents: spec.managedItemNames,
                        staleCommand: false,
                        relayBinaryMissing: relayMissing
                    ))
                    : .providerNotPresent
            )
        }
        return HookHealthInspector.Report(entries: consentedEntries + bootstrap)
    }

    /// Re-install drifted (consented) providers per the health report. Always atomically overwrites the relay each time:
    /// healthy config only proves the path exists, not that this independently deployed binary matches the current app bundle version.
    ///
    /// `providerNotInstalled` (config file missing / hooks section cleared / JSON corrupted) is also reinstalled:
    /// the manifest records it as installed = third-party wipe, merge-back at startup. A corrupted file is backed up before being overwritten.
    ///
    /// Reinstall is isolated per provider: one provider's install failure (e.g. a config write error) does not interrupt the others,
    /// the failed one writes no manifest entry (retried next tick) and does not throw; its error is returned in the result, for
    /// the caller to show the reason. Throws only when the relay cannot be deployed or the manifest cannot be saved.
    @discardableResult
    public func reconcileHealthReport(_ report: HookHealthInspector.Report) async throws -> ReconcileResult {
        guard !report.entries.isEmpty else { return ReconcileResult(providers: [:]) }
        try RelayBinaryDeployer.deploy(
            .init(bundledURL: relayBundledURL, destinationURL: relayDestinationURL),
            fileManager: fileManager
        )
        let now = Date()
        var entries: [HookManifestJournal.Manifest.Entry] = []
        var outcomes: [String] = []
        var results: [String: ReconcileResult.ProviderResult] = [:]
        for health in report.entries {
            guard let spec = providers.first(where: { $0.provider == health.provider }) else { continue }
            switch health.status {
            case .providerNotPresent:
                // CLI not installed produces no entry: stale manifest entries on a machine whose CLI was uninstalled are removed with this
                // persist, and the bootstrap branch installs automatically once the directory reappears.
                outcomes.append("\(health.provider)=notPresent")
                results[health.provider] = .notPresent
            case .healthy:
                // healthy: keep the original manifest entry (if any). Codex one-click trust still needs reassertion:
                // a trust hash algorithm fix / Codex-side normalization change can leave a stale
                // hash in config.toml (hooks.json itself has no drift), and without reassertion the trust button stays stuck in /hooks.
                // The reassertion result is written back to the entry's pending marker — the manifest is the on-disk source of truth for
                // the health-patrol exemption, and after the user upgrades codex past the version gate the exemption is lifted automatically here.
                // The health check compares commands only, so an entry the current catalog shapes differently — a changed
                // timeout — is not drift: the catalog is merged again so the change reaches an installed provider. It writes only on a
                // difference; a merge failure is retried by the next reconcile and leaves the entry as it is.
                if spec.format != .pluginFiles {
                    do {
                        let change = try managedHooksChange(spec)
                        // Also with nothing to merge: the trust self-heal below writes `config.toml`.
                        try keepOriginals(spec)
                        try change?.write()
                    } catch {
                        SlashVibeLog.log(
                            "hook catalog merge failed provider=\(health.provider): \(error)",
                            category: .agent,
                            level: .warning
                        )
                    }
                }
                let existing = HookManifestJournal.load(url: manifestURL, fileManager: fileManager)?
                    .entries.first(where: { $0.provider == health.provider })
                var trustPendingReason = existing?.trustPendingReason
                var trustPending: CodexTrustPendingReason?
                if spec.managesHookTrust {
                    // Self-heal is best effort: failure does not interrupt reconcile (the other providers' manifest
                    // merge still persists), but a warning trace must be logged — this was once the only silent failure point
                    // of the whole trust chain; the explicit error surface is still the switch install / retry-trust path.
                    do {
                        try ensureCodexHookTrust(spec: spec, marker: "# slashvibe-\(spec.provider)-managed", backsUp: true)
                        trustPendingReason = nil
                    } catch {
                        trustPending = codexTrustPendingReason(from: error)
                        trustPendingReason = trustPending?.diagnosticText
                        SlashVibeLog.log(
                            "codex hook trust self-heal failed: \(error)",
                            category: .agent,
                            level: .warning
                        )
                    }
                }
                if let existing {
                    entries.append(existing.withTrustPendingReason(trustPendingReason))
                }
                outcomes.append("\(health.provider)=healthy")
                results[health.provider] = .connected(trustPending: trustPending)
            case .providerNotInstalled, .drift:
                do {
                    guard let install = try installProvider(spec, installedAt: now) else {
                        outcomes.append("\(health.provider)=notPresent")
                        results[health.provider] = .notPresent
                        break
                    }
                    entries.append(install.entry)
                    results[health.provider] = .connected(trustPending: install.trustPendingReason)
                    if let reason = install.trustPendingReason {
                        outcomes.append("\(health.provider)=installed(trustPending:\(reason.diagnosticText))")
                    } else {
                        outcomes.append("\(health.provider)=installed")
                    }
                } catch {
                    SlashVibeLog.log(
                        "hook install failed provider=\(health.provider): \(error)",
                        category: .agent,
                        level: .error
                    )
                    outcomes.append("\(health.provider)=installFailed")
                    results[health.provider] = .failed(error)
                }
            }
        }
        let manifest = HookManifestJournal.Manifest(
            version: 1, slashvibeVersion: slashvibeVersion, installedAt: now, entries: entries
        )
        try HookManifestJournal.save(manifest, url: manifestURL, fileManager: fileManager)
        SlashVibeLog.log(
            "hook reconcile: \(outcomes.joined(separator: " "))",
            category: .agent,
            level: .info
        )
        return ReconcileResult(providers: results)
    }

    // MARK: - per-provider install / uninstall (switch-driven)

    /// Whether the provider's CLI is on this machine: the criterion matches install deferral (the config directory is created by the CLI's
    /// first run), for the UI to present the intermediate state "consented, will integrate automatically once the CLI is installed".
    public func cliPresent(named name: String) -> Bool {
        guard let spec = providers.first(where: { $0.provider == name }) else { return false }
        return providerConfigDirExists(spec)
    }

    /// Install a single provider (deploy relay → write config → feature flag → Codex trust).
    /// A trust-step failure does not roll back the install, see `InstallOutcome`. When the CLI is not installed (config directory does not exist)
    /// no error is raised: install is deferred until the directory appears, and the health patrol installs it later.
    @discardableResult
    public func installProvider(named name: String) async throws -> InstallOutcome {
        guard let spec = providers.first(where: { $0.provider == name }) else {
            throw InstallError.providerNotFound
        }
        try RelayBinaryDeployer.deploy(
            .init(bundledURL: relayBundledURL, destinationURL: relayDestinationURL),
            fileManager: fileManager
        )
        let installedAt = Date()
        let install = try installProvider(spec, installedAt: installedAt)

        // Manifest merge: keep other providers' entries, replace/append this provider's;
        // when the CLI is not installed, this provider's stale entry is removed here as well.
        var existingEntries = HookManifestJournal.load(url: manifestURL, fileManager: fileManager)?.entries ?? []
        existingEntries.removeAll { $0.provider == name }
        if let install {
            existingEntries.append(install.entry)
        } else {
            // CLI not installed is a normal state, not a failure: consent still takes effect (switch does not bounce back), no config is written;
            // after the user installs the CLI the health patrol installs it automatically.
            SlashVibeLog.log(
                "hook install deferred provider=\(name) reason=configDirMissing",
                category: .agent,
                level: .info
            )
        }
        try HookManifestJournal.save(
            HookManifestJournal.Manifest(
                version: 1, slashvibeVersion: slashvibeVersion,
                installedAt: installedAt, entries: existingEntries
            ),
            url: manifestURL,
            fileManager: fileManager
        )
        guard let install else { return .trusted }
        if let reason = install.trustPendingReason {
            SlashVibeLog.log(
                "hook install ok provider=\(name) trustPending=\(reason.diagnosticText)",
                category: .agent,
                level: .info
            )
        } else {
            SlashVibeLog.log(
                "hook install ok provider=\(name)",
                category: .agent,
                level: .info
            )
        }
        return InstallOutcome(trustPendingReason: install.trustPendingReason)
    }

    /// Uninstall a single provider: keep the originals, back up each configuration file right before changing it, remove managed
    /// hooks + Codex trust entries + manifest entry. Plugin files are SlashVibe's own and are removed without a backup.
    /// Every configuration file is read before the first write: one that cannot be read fails the uninstall with nothing changed.
    /// The relay binary is kept (it may be shared by other providers; startup reconcile refreshes it as needed).
    public func uninstallProvider(named name: String) async throws {
        guard let spec = providers.first(where: { $0.provider == name }) else {
            throw InstallError.providerNotFound
        }
        if spec.format == .pluginFiles {
            try uninstallPluginFiles(spec)
            try dropManifestEntry(named: name)
            return
        }

        // Before uninstalling the config, locate our trust entry keys first (find our group in the final hooks.json by marker).
        var trustKeys: Set<String> = []
        if spec.managesHookTrust {
            trustKeys = codexTrustKeys(spec: spec)
        }

        let existingData = try readConfig(at: spec.configPath)
        let preparedData = spec.statusLineSocketPath == nil
            ? existingData
            : try ClaudeStatusLineConfig.uninstall(existingData: existingData)
        let mutation = HookConfigInstaller.uninstallConfig(
            existingData: preparedData,
            format: spec.format
        )
        var trustChange: HookConfigFile.Change?
        if !trustKeys.isEmpty, let flagPath = spec.featureFlagPath, let data = try readConfigToml(at: flagPath) {
            let updated = CodexHookTrustWriter.removingTrustEntries(keys: trustKeys, fromConfigTomlData: data)
            trustChange = updated == data ? nil : HookConfigFile.Change(path: flagPath, before: data, after: updated)
        }
        if mutation.contents != existingData {
            try keepOriginals(spec)
            try HookConfigBackup.write(existingData, of: spec.configPath)
            try HookConfigFile.write(mutation.contents, to: spec.configPath)
        }

        try trustChange?.write()

        try dropManifestEntry(named: name)
    }

    private func dropManifestEntry(named name: String) throws {
        var existingEntries = HookManifestJournal.load(url: manifestURL, fileManager: fileManager)?.entries ?? []
        existingEntries.removeAll { $0.provider == name }
        try HookManifestJournal.save(
            HookManifestJournal.Manifest(
                version: 1, slashvibeVersion: slashvibeVersion,
                installedAt: Date(), entries: existingEntries
            ),
            url: manifestURL,
            fileManager: fileManager
        )
    }

    // MARK: - plugin files (pluginFiles form)

    private func renderedPluginFiles(_ spec: ProviderSpec) -> [HookPluginFileInstaller.RenderedFile] {
        guard let marker = spec.pluginMarker else {
            preconditionFailure("pluginFiles spec \(spec.provider) without marker")
        }
        var substitutions = spec.pluginSubstitutions
        substitutions[HookPluginFileInstaller.relayPathPlaceholder] = relayDestinationURL.path
        substitutions[HookPluginFileInstaller.socketPathPlaceholder] = spec.socketPath
        return HookPluginFileInstaller.render(files: spec.pluginFiles, marker: marker, substitutions: substitutions)
    }

    /// Files in the plugin directory that share a name with a template and actually exist.
    private func existingPluginFiles(_ spec: ProviderSpec) -> [String: Data] {
        let directory = URL(fileURLWithPath: spec.configPath, isDirectory: true)
        var existing: [String: Data] = [:]
        for file in spec.pluginFiles {
            if let data = fileManager.contents(atPath: directory.appendingPathComponent(file.name).path) {
                existing[file.name] = data
            }
        }
        return existing
    }

    /// A same-name file without the marker → reject as a whole, no partial write; files with identical bytes are not rewritten — OpenCode
    /// watches plugin file changes for hot reload, and even an unchanged rewrite would trigger a reload.
    private func installPluginFiles(
        _ spec: ProviderSpec, installedAt: Date
    ) throws -> HookManifestJournal.Manifest.Entry {
        let existing = existingPluginFiles(spec)
        let conflicts = HookPluginFileInstaller.conflicts(existing: existing, marker: spec.pluginMarker ?? "")
        guard conflicts.isEmpty else { throw InstallError.pluginFileConflict(conflicts) }
        let directory = URL(fileURLWithPath: spec.configPath, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in renderedPluginFiles(spec) where existing[file.name] != file.contents {
            try file.contents.write(to: directory.appendingPathComponent(file.name), options: .atomic)
        }
        return HookManifestJournal.Manifest.Entry(
            provider: spec.provider,
            configPath: spec.configPath,
            relayPath: relayDestinationURL.path,
            socketPath: spec.socketPath,
            hookCommand: "'\(relayDestinationURL.path)' --source \(spec.provider) --socket-path '\(spec.socketPath)'",
            managedEvents: spec.managedItemNames,
            installedAt: installedAt
        )
    }

    /// The managed entries and the status line merged into the provider's config as the current catalog shapes them, keeping
    /// third-party hooks. Nil when the result is what is on disk; a file that cannot be read throws `configUnreadable`.
    private func managedHooksChange(_ spec: ProviderSpec) throws -> HookConfigFile.Change? {
        let existingData = try readConfig(at: spec.configPath)
        var preparedData = existingData
        if let socketPath = spec.statusLineSocketPath {
            preparedData = try ClaudeStatusLineConfig.install(
                existingData: existingData, relayPath: relayDestinationURL.path, socketPath: socketPath
            )
        }
        let mutation = HookConfigInstaller.installConfig(
            existingData: preparedData,
            command: managedCommandSpec(for: spec),
            events: spec.managedEvents,
            format: spec.format
        )
        guard let contents = mutation.contents, contents != existingData else { return nil }
        return HookConfigFile.Change(path: spec.configPath, before: existingData, after: contents)
    }

    private func managedCommandSpec(for spec: ProviderSpec) -> HookCommandSpec {
        HookCommandSpec(
            relayPath: relayDestinationURL.path,
            socketPath: spec.socketPath,
            source: spec.provider,
            marker: "# slashvibe-\(spec.provider)-managed"
        )
    }

    /// Delete only files carrying the marker; delete the directory only if it becomes empty, and keep other files the user put in as-is.
    ///
    /// A file that cannot be removed fails the uninstall: the switch must not read off while the agent still loads SlashVibe's file.
    private func uninstallPluginFiles(_ spec: ProviderSpec) throws {
        let marker = spec.pluginMarker ?? ""
        let directory = URL(fileURLWithPath: spec.configPath, isDirectory: true)
        for (name, data) in existingPluginFiles(spec) where String(decoding: data, as: UTF8.self).contains(marker) {
            try fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
        if let rest = try? fileManager.contentsOfDirectory(atPath: directory.path), rest.isEmpty {
            try? fileManager.removeItem(at: directory)
        }
    }

    private func pluginFilesHealth(_ spec: ProviderSpec) -> HookHealthInspector.Report.ProviderHealth {
        let drift = HookPluginFileInstaller.drift(rendered: renderedPluginFiles(spec), existing: existingPluginFiles(spec))
        let relayMissing = !fileManager.fileExists(atPath: relayDestinationURL.path)
        guard drift.isHealthy, !relayMissing else {
            return HookHealthInspector.Report.ProviderHealth(
                provider: spec.provider,
                status: .drift(.init(
                    missingEvents: drift.missingFiles,
                    staleCommand: !drift.staleFiles.isEmpty,
                    relayBinaryMissing: relayMissing
                ))
            )
        }
        return HookHealthInspector.Report.ProviderHealth(provider: spec.provider, status: .healthy)
    }

    // MARK: - per-provider install internals

    /// Return nil = the provider's CLI is not installed (config directory does not exist): no config written, no
    /// manifest entry produced, presentation is left to the caller.
    private func installProvider(
        _ spec: ProviderSpec, installedAt: Date
    ) throws -> (entry: HookManifestJournal.Manifest.Entry, trustPendingReason: CodexTrustPendingReason?)? {
        guard providerConfigDirExists(spec) else { return nil }
        if spec.format == .pluginFiles {
            return (try installPluginFiles(spec, installedAt: installedAt), nil)
        }
        let marker = "# slashvibe-\(spec.provider)-managed"
        let commandSpec = managedCommandSpec(for: spec)
        // Every file is read, and every change is worked out, before the first write: a file that cannot be read, or a Codex
        // configuration that turns hooks off, fails the install with nothing changed. The Codex `config.toml` feature flag
        // (idempotent, never produce a second one) is written before the hooks: when it cannot be written, no hook is left behind.
        let flagChange: HookConfigFile.Change?
        if let featureFlagPath = spec.featureFlagPath {
            let before = try readConfig(at: featureFlagPath)
            flagChange = try CodexHooksFeatureFlag.applied(to: before, at: featureFlagPath).map {
                HookConfigFile.Change(path: featureFlagPath, before: before, after: $0)
            }
        } else {
            flagChange = nil
        }
        let hooksChange = try managedHooksChange(spec)
        try keepOriginals(spec)
        // `config.toml` is backed up once per install, before the first change to it, so the backup holds it as it was; an
        // install that changes nothing in it leaves the backup alone.
        try flagChange?.write()
        try hooksChange?.write()

        // A trust failure does not roll back the install: config is in place, trust is pending, and the UI presents it explicitly.
        var trustPendingReason: CodexTrustPendingReason?
        if spec.managesHookTrust {
            do {
                try ensureCodexHookTrust(spec: spec, marker: marker, backsUp: flagChange == nil)
            } catch {
                trustPendingReason = codexTrustPendingReason(from: error)
            }
        }

        return (HookManifestJournal.Manifest.Entry(
            provider: spec.provider,
            configPath: spec.configPath,
            relayPath: relayDestinationURL.path,
            socketPath: spec.socketPath,
            hookCommand: HookConfigInstaller.command(for: spec.managedEvents[0], spec: commandSpec),
            managedEvents: spec.managedEvents.map(\.eventName),
            installedAt: installedAt,
            trustPendingReason: trustPendingReason?.diagnosticText
        ), trustPendingReason: trustPendingReason)
    }

    private func codexTrustPendingReason(from error: Error) -> CodexTrustPendingReason {
        guard let trustError = error as? CodexHookTrustWriter.TrustError else {
            return .trustWriteFailed
        }
        switch trustError {
        case .codexBinaryMissing:
            return .codexBinaryMissing
        case .codexVersionUnparsable(let outputSnippet):
            return .codexVersionUnparsable(outputSnippet)
        case .unsupportedCodexVersion(let version):
            return .unsupportedCodexVersion(version)
        case .hooksJSONUnreadable, .managedGroupNotFound:
            return .trustWriteFailed
        }
    }

    /// Codex one-click trust: compute the trust entries of our managed handlers from the installed hooks.json and write them to
    /// `config.toml`. Version outside the known range → throw `codexTrustUnavailable` (install is kept, and the UI explicitly
    /// guides manual /hooks trust; never silently pretend to be trusted).
    /// `backsUp`: back up `config.toml` before writing it; false when the caller already backed it up in the same install.
    /// A `config.toml` that exists but cannot be read fails the step and is left as it is.
    private func ensureCodexHookTrust(spec: ProviderSpec, marker: String, backsUp: Bool) throws {
        try CodexHookTrustWriter.assertVersionSupported(
            process: codexVersionProbe ?? CodexHookTrustWriter.runCodexVersionCommand
        )
        guard
            let data = fileManager.contents(atPath: spec.configPath)
        else {
            throw CodexHookTrustWriter.TrustError.hooksJSONUnreadable
        }
        let entries = try CodexHookTrustWriter.trustEntries(
            hooksJSONData: data,
            hooksJSONPath: spec.configPath,
            marker: marker
        )
        guard let flagPath = spec.featureFlagPath else { return }
        let configData = try readConfigToml(at: flagPath) ?? Data()
        let updated = CodexHookTrustWriter.mergingTrustEntries(entries, intoConfigTomlData: configData)
        // No write-back when content is unchanged: startup self-heal passes here every time, avoiding pointless touching of config.toml
        // (Codex may watch that file).
        guard updated != configData else { return }
        if backsUp {
            try HookConfigBackup.write(configData, of: flagPath)
        }
        try HookConfigFile.write(updated, to: flagPath)
    }

    /// Locate our Codex trust entry keys before uninstall (match our group/handler by marker).
    private func codexTrustKeys(spec: ProviderSpec) -> Set<String> {
        let marker = "# slashvibe-\(spec.provider)-managed"
        guard
            let data = try? readConfig(at: spec.configPath),
            let entries = try? CodexHookTrustWriter.trustEntries(
                hooksJSONData: data,
                hooksJSONPath: spec.configPath,
                marker: marker
            )
        else {
            return []
        }
        return Set(entries.map(\.key))
    }

    // MARK: - originals

    /// Keeps the original of each of the provider's files that has none, before a change writes anything. The hooks file answers
    /// for all of them, since `config.toml` carries no marker: with no SlashVibe entry in it, each file is taken as the user's.
    /// With one, as an earlier version left it, only the hooks file's rolling backup can still be the user's, and the change
    /// that follows overwrites it.
    private func keepOriginals(_ spec: ProviderSpec) throws {
        let hooks = try readConfig(at: spec.configPath)
        let isConnected = hooks.map(HookConfigInstaller.holdsManagedEntry) ?? false
        for path in [spec.configPath, spec.featureFlagPath].compactMap({ $0 }) where !HookConfigBackup.hasOriginal(of: path) {
            if !isConnected {
                try HookConfigBackup.writeOriginal(readConfig(at: path), of: path)
            } else if path == spec.configPath, let previous = try rollingBackup(of: path),
                      !HookConfigInstaller.holdsManagedEntry(previous) {
                try HookConfigBackup.writeOriginal(previous, of: path)
            }
        }
    }

    /// nil = there is none. One that cannot be read may be the only copy of the user's file: the change fails like one whose
    /// copy cannot be written.
    private func rollingBackup(of path: String) throws -> Data? {
        do {
            return try readConfig(at: path + HookConfigBackup.suffix)
        } catch InstallError.configUnreadable(_, let reason) {
            throw InstallError.backupFailed(path: path, reason: reason)
        }
    }

    // MARK: - config file read

    /// CLI-not-installed criterion for a provider: the config directory (`~/.claude` / `~/.codex`) is created by the corresponding CLI's
    /// first run, and a missing directory = this machine has no such CLI. Install then has nowhere to land and is treated as "not integrated":
    /// no config written, no error, no failure counting; once the directory appears the health patrol bootstrap branch installs it.
    private func providerConfigDirExists(_ spec: ProviderSpec) -> Bool {
        let configURL = URL(fileURLWithPath: spec.configPath)
        // For the plugin-directory form configPath is `<config root>/plugins/<directory>`; the CLI's first run creates only the config root.
        let root = spec.format == .pluginFiles
            ? configURL.deletingLastPathComponent().deletingLastPathComponent()
            : configURL.deletingLastPathComponent()
        return fileManager.fileExists(atPath: root.path)
    }

    /// Codex trust read-only verification (pure file reads, no spawn, no version gate). When hooks.json cannot be read or the
    /// managed group is absent (not installed / cleared), do not report again on the trust dimension — that is the hooks health check's
    /// job; trust drift is reported only when "hooks are in place but trust entries are missing/mismatched".
    private func hasMissingCodexTrust(spec: ProviderSpec) -> Bool {
        guard let flagPath = spec.featureFlagPath,
              let hooksData = fileManager.contents(atPath: spec.configPath)
        else { return false }
        let missing = (try? CodexHookTrustWriter.missingTrustEntries(
            hooksJSONData: hooksData,
            hooksJSONPath: spec.configPath,
            marker: "# slashvibe-\(spec.provider)-managed",
            configTomlData: (try? readConfig(at: flagPath)) ?? Data()
        )) ?? []
        return !missing.isEmpty
    }

    /// nil = the file does not exist. A file that exists but cannot be read throws `configUnreadable`: the caller must leave it
    /// as it is, never treat it as absent and write a fresh one over it. Health checks read with `try?`: an unreadable file reports
    /// as not installed, and the install that follows names the reason.
    private func readConfig(at path: String) throws -> Data? {
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            guard !Self.isNoSuchFile(error) else { return nil }
            throw InstallError.configUnreadable(path: path, reason: InstallError.reason(of: error))
        }
    }

    /// Codex's `config.toml`, whose trust entries are edited line by line: contents that are not UTF-8 text would be lost that way and
    /// throw `configUnreadable`, like a file that cannot be read.
    private func readConfigToml(at path: String) throws -> Data? {
        guard let data = try readConfig(at: path) else { return nil }
        guard String(data: data, encoding: .utf8) != nil else {
            throw InstallError.configUnreadable(path: path, reason: "not UTF-8 text")
        }
        return data
    }

    /// Nothing is at the path: `ENOENT`, or `ENOTDIR` when a component of its parent is a file. Every other read error is a
    /// file that is there and cannot be read.
    private static func isNoSuchFile(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError { return true }
        guard let posix = error.userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain
        else { return false }
        return posix.code == Int(ENOENT) || posix.code == Int(ENOTDIR)
    }

    private func allMissingReport(specs: [ProviderSpec]) -> HookHealthInspector.Report {
        let entries = specs.map { spec in
            HookHealthInspector.Report.ProviderHealth(
                provider: spec.provider,
                status: providerConfigDirExists(spec)
                    ? .drift(.init(
                        missingEvents: spec.managedItemNames,
                        staleCommand: false,
                        relayBinaryMissing: !fileManager.fileExists(atPath: relayDestinationURL.path)
                    ))
                    : .providerNotPresent
            )
        }
        return HookHealthInspector.Report(entries: entries)
    }
}
