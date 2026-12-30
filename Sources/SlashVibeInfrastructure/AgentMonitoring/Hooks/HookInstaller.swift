import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Hook install orchestration: chains `RelayBinaryDeployer` (deploy) → `HookConfigInstaller` (install) → backup → `HookManifestJournal`; supports per-provider
/// install / uninstall (the two-switch model of onboarding and the settings page), and at launch runs
/// `HookHealthInspector` (health check) → drift repair for providers that have **consented to integration**.
///
/// Serial actor: install / uninstall / healthCheck are mutually exclusive to avoid file-system races. Each configuration file
/// has a rolling backup and a kept original next to it (`HookConfigFile`). The manifest is SlashVibe's self-record.
///
/// Inspect and prepare consented configurations before writing either file.
/// An explicit Codex opt-out or uncertain configuration prevents installation and repair.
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
        case unsupportedConfiguration, concurrentEdit, restoreFailed
        /// The user explicitly wrote `hooks = false` in config.toml: do not silently overwrite, tell the user to remove it themselves.
        case userDisabledCodexHooks
        /// The user turned one of SlashVibe's handlers off from Codex's `/hooks`: only the user turns it back on.
        case userDisabledManagedCodexHook
        /// config.toml leaves it in doubt whether Codex runs the hooks: it is left as it is, for the user to check.
        case codexHooksUnknown
        /// A user file with the same name occupies the plugin directory: do not overwrite, do not write partially (inline red text tells the user to handle it).
        case pluginFileConflict([String])
        /// A configuration file exists but cannot be read (permissions, I/O). It is left as it is: replacing it would lose the
        /// user's settings.
        case configUnreadable(path: String, reason: String)
        /// A copy of `<path>` could not be written next to it, or the backup that may hold the user's own file could not be
        /// read, so the file was left unchanged.
        case backupFailed(path: String, reason: String)
        /// A configuration file could not be changed, for example a link into a read-only store.
        case configUnwritable(path: String, reason: String)

        /// Whether Codex runs the hooks is settled in its config.toml, by the user alone: a repair refused for it has not failed.
        var isForTheUserToSettleInCodex: Bool {
            switch self {
            case .userDisabledCodexHooks, .userDisabledManagedCodexHook, .codexHooksUnknown: true
            case .providerNotFound, .unsupportedConfiguration, .concurrentEdit, .restoreFailed, .pluginFileConflict,
                 .configUnreadable, .backupFailed, .configUnwritable: false
            }
        }
    }

    /// What a startup check or patrol found or did for one provider, for the caller to present.
    public enum ProviderResult: Sendable {
        /// Installed this round. `trustPending` is set when the Codex trust entries could not be written.
        case connected(trustPending: CodexTrustPendingReason?)
        /// Found in place. Nothing was tried, or the installed hooks stand after a refused repair.
        case unchanged
        /// The CLI is not installed: nothing was written.
        case notPresent
        /// The install failed with this error and changed nothing; the next round tries again.
        case failed(any Error)
    }

    /// What the system log says about a hook failure: this app's own error names, and only domain and number for any
    /// other error, whose text quotes the user's path. Of an install error only the case name is logged, never its
    /// associated values, which can hold the user's paths. Unparsed `--version` output is third-party text and stays out.
    public static func logLabel(for error: any Error) -> String {
        switch error {
        case let installError as InstallError:
            // Mirror labels a case with associated values by its name; a case without them has no child.
            Mirror(reflecting: installError).children.first?.label ?? "\(installError)"
        case CodexHookTrustWriter.TrustError.codexVersionUnparsable: "codexVersionUnparsable"
        case is RelayBinaryDeployer.DeployError, is CodexHookTrustWriter.TrustError: "\(error)"
        default: LogErrorLabel.describe(error)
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
    func startupHealthCheck(consentedProviders: Set<String>) -> HookHealthInspector.Report {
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
            // Hooks turned off in config.toml, or left in doubt there, are drift too: Codex may skip them however complete
            // hooks.json is, and the reinstall refuses with the same reason, which the user sees. A pending trust does not
            // exempt them.
            if let flagPath = spec.featureFlagPath, let optOut = CodexHookConfiguration.userOptOut(
                in: readConfig(at: flagPath), managedKeys: codexHookKeys(spec, in: [readConfig(at: spec.configPath)])
            ) {
                return HookHealthInspector.Report.ProviderHealth(
                    provider: health.provider,
                    status: .drift(.init(missingEvents: [optOut.description], staleCommand: false, relayBinaryMissing: false))
                )
            }
            if let socketPath = spec.statusLineSocketPath,
               !ClaudeStatusLineConfig.isInstalled(
                existingData: readConfig(at: spec.configPath),
                relayPath: relayDestinationURL.path, socketPath: socketPath
               ) {
                return HookHealthInspector.Report.ProviderHealth(
                    provider: health.provider,
                    status: .drift(.init(missingEvents: ["statusLine"], staleCommand: true, relayBinaryMissing: false))
                )
            }
            // Codex trust drift (hooks.json in place, config.toml missing an entry with a matching hash) and
            // hooks drift both go through drift → the reconcile reinstall branch (reinstall includes trust write-back).
            if spec.managesHookTrust,
               !trustPendingProviders.contains(health.provider),
               hasMissingCodexTrust(spec: spec) {
                return HookHealthInspector.Report.ProviderHealth(
                    provider: health.provider,
                    status: .drift(.init(missingEvents: ["codexTrust"], staleCommand: false, relayBinaryMissing: false))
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
    /// Failures stay local to one provider. Keep its last known installation for the next
    /// inspection. Failure of the shared journal rolls back all writes from this pass.
    @discardableResult
    func reconcileHealthReport(_ report: HookHealthInspector.Report) throws -> [String: ProviderResult] {
        guard !report.entries.isEmpty else { return [:] }
        try RelayBinaryDeployer.deploy(
            .init(bundledURL: relayBundledURL, destinationURL: relayDestinationURL),
            fileManager: fileManager
        )
        let now = Date()
        let previous = HookManifestJournal.load(url: manifestURL, fileManager: fileManager)?.entries ?? []
        var written: [HookConfigFile] = []
        var entries: [HookManifestJournal.Manifest.Entry] = []
        var outcomes: [String] = []
        var results: [String: ProviderResult] = [:]
        for health in report.entries {
            guard let spec = providers.first(where: { $0.provider == health.provider }) else { continue }
            switch health.status {
            case .providerNotPresent:
                // CLI not installed produces no entry: stale manifest entries on a machine whose CLI was uninstalled are removed with this
                // persist, and the bootstrap branch installs automatically once the directory reappears.
                outcomes.append("\(health.provider)=notPresent")
                results[health.provider] = .notPresent
            case .healthy, .providerNotInstalled, .drift:
                // Reapply the catalog on launch, including changed timeouts and trust.
                do {
                    guard let install = try prepareInstall(spec, installedAt: now) else {
                        outcomes.append("\(health.provider)=notPresent")
                        results[health.provider] = .notPresent
                        break
                    }
                    written += try HookConfigFile.apply(install.files, using: fileManager)
                    entries.append(install.entry)
                    results[health.provider] = .connected(trustPending: install.trustPendingReason)
                    if let reason = install.trustPendingReason {
                        outcomes.append("\(health.provider)=installed(trustPending:\(reason.logLabel))")
                    } else {
                        outcomes.append("\(health.provider)=installed")
                    }
                } catch {
                    if let prior = previous.first(where: { $0.provider == health.provider }) {
                        entries.append(prior)
                    }
                    SlashVibeLog.log(
                        "hook install failed provider=\(health.provider): \(Self.logLabel(for: error))",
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
        do {
            try HookManifestJournal.save(manifest, url: manifestURL, fileManager: fileManager)
        } catch {
            try HookConfigFile.restore(written, using: fileManager)
            throw error
        }
        SlashVibeLog.log(
            "hook reconcile: \(outcomes.joined(separator: " "))",
            category: .agent,
            level: .info
        )
        return results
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
        let install = try prepareInstall(spec, installedAt: installedAt)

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
        try HookConfigFile.apply(install?.files ?? [], using: fileManager) {
            try HookManifestJournal.save(
                HookManifestJournal.Manifest(
                    version: 1, slashvibeVersion: slashvibeVersion,
                    installedAt: installedAt, entries: existingEntries
                ),
                url: manifestURL,
                fileManager: fileManager
            )
        }
        guard let install else { return .trusted }
        if let reason = install.trustPendingReason {
            SlashVibeLog.log(
                "hook install ok provider=\(name) trustPending=\(reason.logLabel)",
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

    /// Uninstall a single provider: remove managed hooks + Codex trust entries + manifest entry. Every configuration file is
    /// read before the first write: one that cannot be read fails the uninstall with nothing changed.
    /// The relay binary is kept (it may be shared by other providers; startup reconcile refreshes it as needed).
    /// A hooks file that is not valid hook config is left alone when it names no managed entry, and fails the uninstall
    /// when it does. Codex `config.toml` may use any TOML, but one that ends inside a multi-line value, or whose trust
    /// tables of ours cannot be rewritten (`CodexHookTrustWriter.removingTrustEntries`), fails it too.
    public func uninstallProvider(named name: String) async throws {
        guard let spec = providers.first(where: { $0.provider == name }) else {
            throw InstallError.providerNotFound
        }
        if spec.format == .pluginFiles {
            let files = try pluginFiles(spec).compactMap { file -> HookConfigFile? in
                guard let original = file.original,
                      String(decoding: original, as: UTF8.self).contains(spec.pluginMarker ?? "") else { return nil }
                var change = file
                change.contents = nil
                return change
            }
            try HookConfigFile.apply(files, using: fileManager) { try dropManifestEntry(named: name) }
            if let rest = try? fileManager.contentsOfDirectory(atPath: spec.configPath), rest.isEmpty {
                try? fileManager.removeItem(atPath: spec.configPath)
            }
            return
        }

        var file = try HookConfigFile(spec.configPath)
        if let original = file.original, !HookConfigInstaller.holdsManagedEntry(original),
           (try? validateHooks(original)) == nil {
            try HookConfigFile.apply([file], using: fileManager) { try dropManifestEntry(named: name) }
            return
        }
        let prepared = spec.statusLineSocketPath == nil
            ? file.original : try ClaudeStatusLineConfig.uninstall(existingData: file.original)
        try validateHooks(prepared)
        let mutation = HookConfigInstaller.uninstallConfig(existingData: prepared, format: spec.format)
        file.contents = mutation.contents
        var changes = [file]
        if spec.managesHookTrust, let path = spec.featureFlagPath, let original = file.original,
           file.contents != original {
            let keys = try CodexHookTrustWriter.trustEntries(
                hooksJSONData: original, hooksJSONPath: spec.configPath, marker: "# slashvibe-\(spec.provider)-managed"
            ).map(\.key)
            var flags = try HookConfigFile(path)
            if let data = flags.original, !keys.isEmpty || !mutation.movedHandlers.isEmpty {
                let remaining = try CodexHookTrustWriter.removingTrustEntries(keys: Set(keys), fromConfigTomlData: data)
                if keys.contains(where: { String(decoding: remaining, as: UTF8.self).contains($0) }) {
                    // Trust without a handler in hooks.json is inert, so it does not fail the switch.
                    SlashVibeLog.log("Codex config still names a removed hook", category: .agent, level: .warning)
                }
                flags.contents = try CodexHookConfiguration.movingHandlerState(
                    mutation.movedHandlers, hooksPath: spec.configPath, in: remaining)
                changes.append(flags)
            }
        }
        if changes.contains(where: { $0.contents != $0.original }) { try markUserOriginals(&changes) }
        try HookConfigFile.apply(changes, using: fileManager) { try dropManifestEntry(named: name) }
    }

    /// Marks which files still hold the user's own contents, for the write that follows to keep as their originals. The hooks
    /// file (first) answers for all of them, since `config.toml` carries no marker: with no SlashVibe entry in it, each file is
    /// taken as the user's. With one, as an earlier version left it, only the hooks file's rolling backup can still be.
    private func markUserOriginals(_ files: inout [HookConfigFile]) throws {
        guard files[0].original.map(HookConfigInstaller.holdsManagedEntry) == true else {
            for index in files.indices { files[index].userOriginal = files[index].current }
            return
        }
        guard !files[0].hasOriginal, let previous = try files[0].previousBackup(),
              !HookConfigInstaller.holdsManagedEntry(previous.data) else { return }
        files[0].userOriginal = previous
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

    /// Keep backups outside the watched plugin directory. An unreadable file
    /// or symlink cannot be treated as a free slot for a managed script.
    private func pluginFiles(_ spec: ProviderSpec) throws -> [HookConfigFile] {
        let directory = URL(fileURLWithPath: spec.configPath, isDirectory: true)
        return try spec.pluginFiles.map {
            try HookConfigFile(directory.appendingPathComponent($0.name).path,
                               backupDirectory: relayDestinationURL.deletingLastPathComponent())
        }
    }

    private func existingContents(_ files: [HookConfigFile]) -> [String: Data] {
        var result: [String: Data] = [:]
        for file in files { result[file.url.lastPathComponent] = file.original }
        return result
    }

    private func validateHooks(_ data: Data?) throws {
        guard let data else { return }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["hooks"] == nil || root["hooks"] is [String: [Any]] else {
            throw InstallError.unsupportedConfiguration
        }
    }

    private func managedCommandSpec(for spec: ProviderSpec) -> HookCommandSpec {
        HookCommandSpec(
            relayPath: relayDestinationURL.path,
            socketPath: spec.socketPath,
            source: spec.provider,
            marker: "# slashvibe-\(spec.provider)-managed"
        )
    }

    private func pluginFilesHealth(_ spec: ProviderSpec) -> HookHealthInspector.Report.ProviderHealth {
        let drift: HookPluginFileInstaller.Drift
        do {
            drift = try HookPluginFileInstaller.drift(rendered: renderedPluginFiles(spec),
                                                      existing: existingContents(pluginFiles(spec)))
        } catch {
            SlashVibeLog.log("Hook plugin files unreadable", category: .agent, level: .warning)
            return .init(provider: spec.provider, status: .drift(.init(
                missingEvents: [], staleCommand: true, relayBinaryMissing: false)))
        }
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
    private func prepareInstall(
        _ spec: ProviderSpec, installedAt: Date
    ) throws -> (entry: HookManifestJournal.Manifest.Entry, trustPendingReason: CodexTrustPendingReason?, files: [HookConfigFile])? {
        guard providerConfigDirExists(spec) else { return nil }
        if spec.format == .pluginFiles {
            var files = try pluginFiles(spec)
            let conflicts = HookPluginFileInstaller.conflicts(existing: existingContents(files), marker: spec.pluginMarker ?? "")
            guard conflicts.isEmpty else { throw InstallError.pluginFileConflict(conflicts) }
            let directory = URL(fileURLWithPath: spec.configPath, isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            for (index, rendered) in renderedPluginFiles(spec).enumerated() {
                files[index].contents = rendered.contents
            }
            let entry = HookManifestJournal.Manifest.Entry(
                provider: spec.provider, configPath: spec.configPath, relayPath: relayDestinationURL.path,
                socketPath: spec.socketPath,
                hookCommand: "'\(relayDestinationURL.path)' --source \(spec.provider) --socket-path '\(spec.socketPath)'",
                managedEvents: spec.managedItemNames, installedAt: installedAt)
            return (entry, nil, files)
        }
        let marker = "# slashvibe-\(spec.provider)-managed"
        let commandSpec = managedCommandSpec(for: spec)
        var file = try HookConfigFile(spec.configPath)
        if let socket = spec.statusLineSocketPath {
            file.contents = try ClaudeStatusLineConfig.install(
                existingData: file.original, relayPath: relayDestinationURL.path, socketPath: socket)
        }
        try validateHooks(file.contents)
        let mutation = HookConfigInstaller.installConfig(
            existingData: file.contents, command: commandSpec, events: spec.managedEvents, format: spec.format)
        guard mutation.managedHooksPresent, let json = mutation.contents else {
            throw InstallError.unsupportedConfiguration
        }
        file.contents = json
        var changes = [file]
        var trustPendingReason: CodexTrustPendingReason?
        if let path = spec.featureFlagPath {
            var flags = try HookConfigFile(path)
            // Respect an opt-out at both the current and proposed positions of a managed handler.
            if let optOut = CodexHookConfiguration.userOptOut(
                in: flags.original, managedKeys: codexHookKeys(spec, in: [file.original, json])
            ) {
                throw optOut
            }
            let prepared = try CodexHookConfiguration.prepare(flags.original ?? Data(), installing: true)
            let config = try CodexHookConfiguration.movingHandlerState(
                mutation.movedHandlers, hooksPath: spec.configPath, in: prepared)
            var updated = config
            if spec.managesHookTrust {
                guard !spec.configPath.contains(where: { $0 == "\"" || $0 == "\\" || $0.isNewline }) else {
                    throw InstallError.unsupportedConfiguration
                }
                do {
                    let entries = try CodexHookTrustWriter.trustEntries(
                        hooksJSONData: json, hooksJSONPath: spec.configPath, marker: marker)
                    try CodexHookTrustWriter.assertVersionSupported(
                        process: codexVersionProbe ?? CodexHookTrustWriter.runCodexVersionCommand)
                    updated = CodexHookTrustWriter.mergingTrustEntries(entries, intoConfigTomlData: config)
                } catch {
                    trustPendingReason = codexTrustPendingReason(from: error)
                    // The pending reason merges several writer errors, so the cause is recorded here.
                    SlashVibeLog.log("codex hook trust step failed: \(Self.logLabel(for: error))",
                                     category: .agent, level: .warning)
                }
            }
            _ = try CodexHookConfiguration.prepare(updated, installing: false)
            flags.contents = updated
            changes.append(flags)
        }
        try markUserOriginals(&changes)

        return (HookManifestJournal.Manifest.Entry(
            provider: spec.provider,
            configPath: spec.configPath,
            relayPath: relayDestinationURL.path,
            socketPath: spec.socketPath,
            hookCommand: HookConfigInstaller.command(for: spec.managedEvents[0], spec: commandSpec),
            managedEvents: spec.managedEvents.map(\.eventName),
            installedAt: installedAt,
            trustPendingReason: trustPendingReason?.diagnosticText
        ), trustPendingReason: trustPendingReason, files: changes)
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
            configTomlData: readConfig(at: flagPath) ?? Data()
        )) ?? []
        return !missing.isEmpty
    }

    /// The keys Codex stores the state of our handlers under, for the handlers the hooks files hold. A missing file, or one
    /// that is not hook config, holds none.
    private func codexHookKeys(_ spec: ProviderSpec, in hooksFiles: [Data?]) -> Set<String> {
        Set(hooksFiles.compactMap { $0 }.flatMap { data in
            (try? CodexHookTrustWriter.trustEntries(
                hooksJSONData: data, hooksJSONPath: spec.configPath, marker: "# slashvibe-\(spec.provider)-managed"
            ))?.map(\.key) ?? []
        })
    }

    private func readConfig(at path: String) -> Data? {
        guard fileManager.fileExists(atPath: path) else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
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
