import Darwin
import Foundation
import SlashVibeDeviceProtocols
import Testing
import SlashVibeDomain
@testable import SlashVibeInfrastructure

/// HookInstaller orchestration tests: bootstrap of a provider missing from the manifest,
/// merge-back after a third-party wipe, and leaving a healthy install alone.
@Suite struct HookInstallerTests {

    private let dir: URL
    private let relayURL: URL
    private let bundledRelayURL: URL
    private let manifestURL: URL

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hook-coordinator-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dir = dir
        self.relayURL = dir.appendingPathComponent("hook-relay")
        self.bundledRelayURL = dir.appendingPathComponent("bundled-relay")
        self.manifestURL = dir.appendingPathComponent("hook-manifest.json")
        try Data("deployed-old".utf8).write(to: relayURL)
        try Data("bundled-current".utf8).write(to: bundledRelayURL)
    }

    // MARK: - fixtures

    private func claudeSpec(statusLineSocketPath: String? = nil) -> HookInstaller.ProviderSpec {
        .init(
            provider: "claude",
            configPath: dir.appendingPathComponent("claude-settings.json").path,
            socketPath: "/tmp/test-claude-code.sock",
            managedEvents: HookConfigInstaller.claudeManagedEvents,
            format: .grouped,
            statusLineSocketPath: statusLineSocketPath
        )
    }

    private func codexSpec(
        configPath: String? = nil,
        featureFlagPath: String? = nil,
        managesHookTrust: Bool = false
    ) -> HookInstaller.ProviderSpec {
        .init(
            provider: "codex",
            configPath: configPath ?? dir.appendingPathComponent("codex-hooks.json").path,
            socketPath: "/tmp/test-codex-cli.sock",
            managedEvents: HookConfigInstaller.codexManagedEvents,
            format: .grouped,
            featureFlagPath: featureFlagPath,
            managesHookTrust: managesHookTrust
        )
    }

    private func makeCoordinator(
        providers: [HookInstaller.ProviderSpec],
        codexVersionProbe: (@Sendable () -> String?)? = nil
    ) -> HookInstaller {
        HookInstaller(
            relayBundledURL: bundledRelayURL,
            relayDestinationURL: relayURL,
            manifestURL: manifestURL,
            providers: providers,
            slashvibeVersion: "test",
            codexVersionProbe: codexVersionProbe
        )
    }

    /// Codex connected with its trust entries written, as the settings switch leaves it.
    private func connectCodex() async throws -> (installer: HookInstaller, hooks: URL, config: URL) {
        let flag = dir.appendingPathComponent("config.toml")
        let spec = codexSpec(featureFlagPath: flag.path, managesHookTrust: true)
        let installer = makeCoordinator(providers: [spec], codexVersionProbe: { "codex-cli 0.149.1" })
        try await installer.installProvider(named: "codex")
        return (installer, URL(fileURLWithPath: spec.configPath), flag)
    }

    /// Each line of `config` that sets one of our hashes, rewritten from the value it holds.
    private func rewritingTrustedHashes(in config: String, _ rewrite: (_ value: Substring) -> String) -> String {
        let setting = "trusted_hash = "
        return config.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix(setting) ? rewrite($0.dropFirst(setting.count)) : String($0) }
            .joined(separator: "\n")
    }

    struct RespelledHash: Sendable {
        let key: String
        let stale: String
    }

    /// TOML spellings of a `trusted_hash` setting that no longer matches. The last value holds lines that look like a
    /// setting and like a table header.
    private static let respelledHashes = [
        RespelledHash(key: #""trusted_hash""#, stale: #""sha256:stale""#),
        RespelledHash(key: "'trusted_hash'", stale: "'sha256:stale'"),
        RespelledHash(key: #""trusted\u005Fhash""#, stale: #""sha256:stale""#),
        RespelledHash(key: "trusted_hash",
                      stale: "\"\"\"\nsha256:stale\ntrusted_hash = 1\n[hooks.state.\"x\"]\n\"\"\""),
    ]

    @Test(.bug(id: "codex-trust-key-spelling", "A respelled trusted_hash kept Codex from being connected again"),
          arguments: HookInstallerTests.respelledHashes)
    func disconnectingRespelledTrustLetsCodexConnectAgain(_ hash: RespelledHash) async throws {
        let (installer, _, flag) = try await connectCodex()
        let connected = try String(contentsOf: flag, encoding: .utf8)
        let respelled = rewritingTrustedHashes(in: connected) { _ in "\(hash.key) = \(hash.stale)" }
        try Data(respelled.utf8).write(to: flag)
        let unconnected = "[features]\nhooks = true\n"

        try await installer.uninstallProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8) == unconnected)
        try await installer.uninstallProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8) == unconnected)

        try await installer.installProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8) == connected)
        try await installer.installProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8) == connected)
    }

    @Test(.bug(id: "codex-trust-key-spelling", "Reconnecting added a second trusted_hash beside a respelled one"),
          arguments: HookInstallerTests.respelledHashes)
    func reconnectingChangesOnlyTheStaleHashValue(_ hash: RespelledHash) async throws {
        let (installer, _, flag) = try await connectCodex()
        let connected = try String(contentsOf: flag, encoding: .utf8)
        let respelled = rewritingTrustedHashes(in: connected) { _ in "  \(hash.key) = \(hash.stale)  # mine" }
        try Data(respelled.utf8).write(to: flag)

        try await installer.installProvider(named: "codex")

        let expected = rewritingTrustedHashes(in: connected) { "  \(hash.key) = \($0)  # mine" }
        #expect(try String(contentsOf: flag, encoding: .utf8) == expected)
        try await installer.installProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8) == expected)
    }

    @Test(.bug(id: "codex-trust-key-spelling", "Each connect and disconnect left the config longer"),
          arguments: [
              "[features]\nhooks = true\n",
              "[features]\r\nhooks = true\r\n",
              "\u{FEFF}[features]\nhooks = true\n",
              "\u{FEFF}# mine\r\n[features]\r\nhooks = true\r\n\r\n",
          ])
    func disconnectingRemovesExactlyWhatConnectingAdded(_ original: String) async throws {
        let newline = original.contains("\r\n") ? "\r\n" : "\n"
        let flag = dir.appendingPathComponent("config.toml")
        try Data(original.utf8).write(to: flag)
        for _ in 1...3 {
            let (installer, _, _) = try await connectCodex()
            #expect(try Data(contentsOf: flag).starts(with: Data(original.utf8)))
            try await installer.uninstallProvider(named: "codex")
            #expect(try Data(contentsOf: flag) == Data(original.utf8))
        }

        let (installer, _, _) = try await connectCodex()
        let later = Data([newline, "[mine]", newline, "note = 1", newline].joined().utf8)
        try (Data(contentsOf: flag) + later).write(to: flag)
        try await installer.uninstallProvider(named: "codex")

        #expect(try Data(contentsOf: flag) == Data(original.utf8) + later)
    }

    struct HeaderSpelling: Sendable {
        let open: String
        let close: String
    }

    @Test(.bug(id: "codex-trust-key-spelling", "A respelled trust table header was refused or left behind"),
          arguments: [
              HeaderSpelling(open: "[hooks.state.'", close: "']"),
              HeaderSpelling(open: "[ hooks . \"state\" . \"", close: "\" ]  # note"),
          ])
    func respelledTrustTablesAreFoundByConnectAndDisconnect(_ header: HeaderSpelling) async throws {
        let (installer, _, flag) = try await connectCodex()
        let respelled = try String(contentsOf: flag, encoding: .utf8)
            .replacingOccurrences(of: "[hooks.state.\"", with: header.open)
            .replacingOccurrences(of: "\"]\n", with: header.close + "\n")
        try Data(respelled.utf8).write(to: flag)

        try await installer.installProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8) == respelled)
        try await installer.uninstallProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8) == "[features]\nhooks = true\n")
    }

    /// Lines standing where one of our hashes stood, and what a connect says of them: a line that cannot be read may be the
    /// `enabled` of our handler. The bracketed ones have taken in a table the user wrote.
    private static let unrewritableTrustLines: [(String, HookInstaller.InstallError)] = [
        ("note = \"unfinished\n", .codexHooksUnknown),
        ("not toml\n", .codexHooksUnknown),
        ("\"a\\qb\" = 1\n", .codexHooksUnknown),
        ("trusted_hash = [\n[projects.x]\ntrust_level = \"trusted\"\n]\n", .unsupportedConfiguration),
        ("trusted_hash = \"a\" [\n[projects.x]\ntrust_level = \"trusted\"\n] \"b\"\n", .unsupportedConfiguration),
        ("trusted_hash = \"\"\"a\"\"\" [\n[projects.x]\ntrust_level = \"trusted\"\n]\n", .unsupportedConfiguration),
        ("enabled = {\n[projects.x]\ntrust_level = \"trusted\"\n}\n", .codexHooksUnknown),
        ("trusted_content_hash = [\"a\"]\n", .unsupportedConfiguration),
    ]

    @Test(.bug(id: "codex-trust-key-spelling", "Rewriting an unreadable or unclosed trust table lost the user's lines"),
          arguments: HookInstallerTests.unrewritableTrustLines)
    func connectAndDisconnectAreRefusedWhileOurTrustTableCannotBeRewritten(
        _ lines: String, connectError: HookInstaller.InstallError
    ) async throws {
        let (installer, hooks, flag) = try await connectCodex()
        var config = try String(contentsOf: flag, encoding: .utf8)
        let hash = try #require(config.range(of: "trusted_hash = \"sha256:[0-9a-f]+\"\n", options: .regularExpression))
        config.replaceSubrange(hash, with: lines)
        try Data(config.utf8).write(to: flag)
        let files = [hooks, flag, manifestURL]
        let previous = try files.map { try Data(contentsOf: $0) }

        await #expect(throws: connectError) {
            try await installer.installProvider(named: "codex")
        }
        await #expect(throws: HookInstaller.InstallError.unsupportedConfiguration) {
            try await installer.uninstallProvider(named: "codex")
        }

        #expect(try files.map { try Data(contentsOf: $0) } == previous)
    }

    @Test(.bug(id: "codex-trust-key-spelling", "Disconnecting must leave what is not ours as it was written"))
    func disconnectingKeepsOtherTrustTablesAndUnreadableLines() async throws {
        let flag = dir.appendingPathComponent("config.toml")
        let theirs = "[features]\nhooks = true\n[hooks.state.\"other\"]\n"
            + "\"trusted_hash\" = \"sha256:theirs\"\n'enabled' = false\n"
        try Data(theirs.utf8).write(to: flag)
        let (installer, _, _) = try await connectCodex()
        #expect(try Data(contentsOf: flag).starts(with: Data(theirs.utf8)))
        let unreadable = "[not a table]\nnot toml\n"
        try (Data(contentsOf: flag) + Data(unreadable.utf8)).write(to: flag)

        try await installer.uninstallProvider(named: "codex")

        #expect(try String(contentsOf: flag, encoding: .utf8) == theirs + unreadable)
    }

    /// Shape for a CLI that is not installed: configPath falls under a directory that "is only created on the CLI's first run".
    private func absentCLISpec() -> HookInstaller.ProviderSpec {
        .init(
            provider: "claude",
            configPath: dir.appendingPathComponent("absent-claude/settings.json").path,
            socketPath: "/tmp/test-claude-code.sock",
            managedEvents: HookConfigInstaller.claudeManagedEvents,
            format: .grouped
        )
    }

    private func commandSpec(_ spec: HookInstaller.ProviderSpec) -> HookCommandSpec {
        HookCommandSpec(
            relayPath: relayURL.path,
            socketPath: spec.socketPath,
            source: spec.provider,
            marker: "# slashvibe-\(spec.provider)-managed"
        )
    }

    private func installConfigToDisk(_ spec: HookInstaller.ProviderSpec) throws {
        let mutation = HookConfigInstaller.installConfig(
            existingData: nil,
            command: commandSpec(spec),
            events: spec.managedEvents,
            format: spec.format
        )
        try mutation.contents?.write(to: URL(fileURLWithPath: spec.configPath), options: .atomic)
    }

    private func manifestEntry(for spec: HookInstaller.ProviderSpec) throws -> HookManifestJournal.Manifest.Entry {
        .init(
            provider: spec.provider,
            configPath: spec.configPath,
            relayPath: relayURL.path,
            socketPath: spec.socketPath,
            hookCommand: HookConfigInstaller.command(for: spec.managedEvents[0], spec: commandSpec(spec)),
            managedEvents: spec.managedEvents.map(\.eventName),
            installedAt: Date()
        )
    }

    private func hookKeys(ofConfigAt path: String) throws -> [String] {
        let data = try #require(FileManager.default.contents(atPath: path))
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try #require(root["hooks"] as? [String: Any])
        return Array(hooks.keys).sorted()
    }

    /// Timeouts of every hook installed for an event, in file order.
    private func timeouts(ofEvent eventName: String, inConfigAt path: String) throws -> [Int] {
        let data = try #require(FileManager.default.contents(atPath: path))
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try #require(root["hooks"] as? [String: Any])
        let groups = try #require(hooks[eventName] as? [Any])
        return groups.flatMap { group in
            ((group as? [String: Any])?["hooks"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["timeout"] as? Int }
        }
    }

    // MARK: - system log labels

    @Test
    func failedHookFileWriteIsLoggedWithoutTheUsersFilePath() {
        let error = CocoaError(
            .fileWriteNoPermission, userInfo: [NSFilePathErrorKey: "/Users/PRIVATE-MARKER/.codex/config.toml"])

        #expect(HookInstaller.logLabel(for: error) == "NSCocoaErrorDomain 513")
    }

    @Test(arguments: [
        (CodexHookTrustWriter.TrustError.hooksJSONUnreadable, "hooksJSONUnreadable"),
        (CodexHookTrustWriter.TrustError.codexVersionUnparsable("PRIVATE-MARKER"), "codexVersionUnparsable"),
    ])
    func trustWriterFailureIsStillLoggedByName(error: CodexHookTrustWriter.TrustError, logged: String) {
        #expect(HookInstaller.logLabel(for: error) == logged)
    }

    @Test
    func installFailureWithAssociatedValuesIsLoggedByNameOnly() {
        let error = HookInstaller.InstallError.pluginFileConflict(["PRIVATE-MARKER.js"])

        #expect(HookInstaller.logLabel(for: error) == "pluginFileConflict")
    }

    // MARK: - bootstrap (in spec but not in manifest)

    @Test
    func claudeStatusLineIsInstalledRepairedAndRestoredWithProvider() async throws {
        let spec = claudeSpec(statusLineSocketPath: "/tmp/quota.sock")
        let configURL = URL(fileURLWithPath: spec.configPath)
        let original = Data("{\"statusLine\":{\"type\":\"command\",\"command\":\"third-party-statusline\"},\"theme\":\"dark\"}".utf8)
        try original.write(to: configURL)
        let coordinator = makeCoordinator(providers: [spec])
        try await coordinator.installProvider(named: "claude")
        let installed = try Data(contentsOf: configURL)
        #expect(ClaudeStatusLineConfig.isInstalled(
            existingData: installed, relayPath: relayURL.path, socketPath: "/tmp/quota.sock"
        ))
        let healthy = await coordinator.startupHealthCheck(consentedProviders: ["claude"])
        #expect(healthy.entries.first?.status == .healthy)

        // hooks are healthy but statusLine is missing: an upgraded old install / third-party rewrite must also be detected.
        var overwritten = try #require(JSONSerialization.jsonObject(with: installed) as? [String: Any])
        overwritten["statusLine"] = ["type": "command", "command": "new-statusline", "padding": 3]
        try JSONSerialization.data(withJSONObject: overwritten).write(to: configURL)
        let drift = await coordinator.startupHealthCheck(consentedProviders: ["claude"])
        #expect(drift.entries.first?.status != .healthy)
        try await coordinator.reconcileHealthReport(drift)
        try await coordinator.uninstallProvider(named: "claude")
        let restored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        let status = try #require(restored["statusLine"] as? [String: Any])
        #expect(status["command"] as? String == "new-statusline")
        #expect(status["padding"] as? Int == 3)
        #expect(restored["theme"] as? String == "dark")
        #expect(restored["hooks"] == nil)
    }

    @Test
    func invalidClaudeSettingsAreLeftIntactWhenInstallingStatusLine() async throws {
        let spec = claudeSpec(statusLineSocketPath: "/tmp/quota.sock")
        let configURL = URL(fileURLWithPath: spec.configPath)
        let original = Data("invalid settings".utf8)
        try original.write(to: configURL)
        let coordinator = makeCoordinator(providers: [spec])
        await #expect(throws: ClaudeStatusLineConfig.ConfigError.invalidSettings) {
            try await coordinator.installProvider(named: "claude")
        }
        #expect(try Data(contentsOf: configURL) == original)
    }

    @Test
    func providerAbsentFromManifestIsBootstrappedAndInstalledByReconcile() async throws {
        // Simulates an existing install from before Claude was integrated: the manifest records only codex, and the codex config is present (healthy)
        let codex = codexSpec()
        try installConfigToDisk(codex)
        try HookManifestJournal.save(
            .init(version: 1, slashvibeVersion: "test", installedAt: Date(), entries: [try manifestEntry(for: codex)]),
            url: manifestURL
        )

        let coordinator = makeCoordinator(providers: [codex, claudeSpec()])
        let report = await coordinator.startupHealthCheck(consentedProviders: ["claude", "codex"])

        let claudeHealth = try #require(report.entries.first { $0.provider == "claude" })
        guard case .drift(let detail) = claudeHealth.status else {
            Issue.record("expected drift for un-manifested provider, got \(claudeHealth.status)")
            return
        }
        #expect(detail.missingEvents.count == HookConfigInstaller.claudeManagedEvents.count)

        try await coordinator.reconcileHealthReport(report)

        let keys = try hookKeys(ofConfigAt: claudeSpec().configPath)
        #expect(keys.count == HookConfigInstaller.claudeManagedEvents.count)
        let saved = try #require(HookManifestJournal.load(url: manifestURL))
        #expect(saved.entries.map(\.provider).sorted() == ["claude", "codex"])
    }

    // MARK: - wipe merge-back

    /// The two third-party wipe shapes share one repair path: whole-file deletion is reported as providerNotInstalled,
    /// a rewritten hooks section is reported as drift; reconcile restores the managed entries in both, and the rewritten-section shape also
    /// keeps the third-party Notification.
    enum ConfigWipe: Sendable, CaseIterable {
        case fileRemoved
        case hooksSection
    }

    @Test(arguments: ConfigWipe.allCases)
    func wipedConfigIsReinstalledOnReconcile(wipe: ConfigWipe) async throws {
        let claude = claudeSpec()
        try installConfigToDisk(claude)
        try HookManifestJournal.save(
            .init(version: 1, slashvibeVersion: "test", installedAt: Date(), entries: [try manifestEntry(for: claude)]),
            url: manifestURL
        )
        switch wipe {
        case .fileRemoved:
            // Third-party wipe: the whole config file is deleted
            try FileManager.default.removeItem(atPath: claude.configPath)
        case .hooksSection:
            // Third party rewrites the hooks section: managed entries are all cleared, only their own Notification is left
            let thirdPartyGroup: [String: Any] = [
                "matcher": "*",
                "hooks": [
                    ["type": "command", "command": "/bin/sh -c 'third-party-bridge --source claude'"]
                ] as [Any],
            ]
            let thirdPartyOnly: [String: Any] = [
                "hooks": ["Notification": [thirdPartyGroup] as [Any]]
            ]
            let wiped = try JSONSerialization.data(withJSONObject: thirdPartyOnly, options: [.prettyPrinted, .sortedKeys])
            try wiped.write(to: URL(fileURLWithPath: claude.configPath), options: .atomic)
        }

        let coordinator = makeCoordinator(providers: [claude])
        let report = await coordinator.startupHealthCheck(consentedProviders: ["claude", "codex"])
        let health = try #require(report.entries.first)
        if case .fileRemoved = wipe {
            guard case .providerNotInstalled = health.status else {
                Issue.record("expected providerNotInstalled, got \(health.status)")
                return
            }
        }

        try await coordinator.reconcileHealthReport(report)

        let keys = try hookKeys(ofConfigAt: claude.configPath)
        switch wipe {
        case .fileRemoved:
            #expect(keys.count == HookConfigInstaller.claudeManagedEvents.count)
        case .hooksSection:
            // managed entries all return + the third-party Notification is kept
            #expect(keys.count == HookConfigInstaller.claudeManagedEvents.count + 1)
            #expect(keys.contains("Notification"))
            #expect(keys.contains("PermissionRequest"))
        }
    }

    // MARK: - Switch model (consent-driven + idempotent flag + trust)

    /// Install red line: at most one `hooks = true` in `config.toml` — repeated installs do not produce a second one.
    /// The user explicitly set `hooks = false`: not silently overridden; install reports userDisabledCodexHooks and the file is left as is.
    @Test
    func userDisabledHooksFailsLoudlyWithoutOverwrite() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let original = "# User's own config\n\n[features]\nhooks = false\n"
        try original.write(to: URL(fileURLWithPath: flagPath), atomically: true, encoding: .utf8)

        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: false)
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })
        do {
            _ = try await coordinator.installProvider(named: "codex")
            Issue.record("expected userDisabledCodexHooks")
        } catch {
            guard case HookInstaller.InstallError.userDisabledCodexHooks = error else {
                Issue.record("unexpected error \(error)")
                return
            }
        }
        let after = try String(contentsOf: URL(fileURLWithPath: flagPath), encoding: .utf8)
        #expect(after == original)
    }

    /// Whole `config.toml` files that say nothing about the hooks flag.
    private static let unrelatedTOML = [
        #"""
        [desktop.open-in-target-preferences.perPath]
        "/Users/someone/projects/demo" = "editor"
        "/Users/someone/a=b # c]" = "terminal"
        [[skills.config]]
        path = "/Users/someone/skills/one"
        enabled = false
        [skills.config.env]
        NAME = "one"
        [[skills.config]]
        path = "/Users/someone/skills/two"
        enabled = true
        [skills.config.env]
        NAME = "two"
        [hooks.state."/Users/someone/hooks.json:stop:0:0"]
        trusted_hash = "sha256:00"
        [projects."/Users/someone/projects/demo"]
        trust_level = "trusted"

        """#,
        "roots = [\n  \"a\", # first ]\n  [\"b\"],\n]\n",
        "instructions = \"\"\"\n[features]\nhooks = false\n\"\"\"\n",
        "prompt = '''\n[features]\nhooks = false\n'''\n",
        "tui.theme = \"dark\"\nprofiles . 'a.b' . model = \"mine\"\n",
        "since = 1979-05-27 07:32:00Z\nday = 1979-05-27\nlimit = 1_000\nmask = 0xFF\nratio = -1.5e+3\n",
        "[features.multi_agent]\nenabled = true\n",
        "[hooks.state.\"/Users/someone/hooks.json:stop:0:0\"]\nenabled = false\ntrusted_content_hash = \"00\"\n",
        "model = \"mine\"\r\nargs = [\r\n  \"-l\",\r\n]\r\n[[history]]\r\nname = \"local\"\r\n",
        "[hooks.state.'x']\n",
        "\"tab\there \\x41 \\e \\U0001F600\" = 1\n\"\u{301}mark\" = 2\n",
        // Names that differ only in Unicode normalization are different names.
        "\"\u{E9}\" = 1\n\"e\u{301}\" = 2\n[t.\"\u{E9}\"]\n[t.\"e\u{301}\"]\n[[\"\u{E9}\"]]\n[\"e\u{301}\"]\n",
    ]

    @Test(.bug(id: "codex-connect-valid-toml", "Ordinary settings in config.toml kept Codex from being connected"),
          arguments: HookInstallerTests.unrelatedTOML)
    func connectOnlyAddsAfterTheUsersUnrelatedTOML(_ toml: String) async throws {
        let original = Data(toml.utf8)
        let newline = toml.contains("\r\n") ? "\r\n" : "\n"
        try original.write(to: dir.appendingPathComponent("config.toml"))

        let (installer, hooks, flag) = try await connectCodex()

        let ourTrust = "[hooks.state.\"\(hooks.path):"
        var connected = try Data(contentsOf: flag)
        #expect(connected.starts(with: original))
        let added = String(decoding: connected.dropFirst(original.count), as: UTF8.self)
        #expect(added.hasPrefix(["[features]", "hooks = true", ""].joined(separator: newline)))
        #expect(added.contains(ourTrust))

        // Settings written after the trust tables must not disturb a second connect or the disconnect.
        let later = Data(["[[later]]", "note = \"\"\"", "[hooks.state.\"x\"]", "\"\"\"", ""]
            .joined(separator: newline).utf8)
        connected += later
        try connected.write(to: flag)
        try await installer.installProvider(named: "codex")
        #expect(try Data(contentsOf: flag) == connected)

        try await installer.uninstallProvider(named: "codex")

        let remaining = try Data(contentsOf: flag)
        #expect(remaining.starts(with: original))
        #expect(remaining.suffix(later.count) == later)
        #expect(!String(decoding: remaining, as: UTF8.self).contains(ourTrust))
    }

    @Test(.bug(id: "codex-connect-valid-toml", "Ordinary settings in config.toml kept Codex from being connected"),
          arguments: [
              ("[[skills.config]]\nenabled = true\n[features] # mine\nweb = true\n[features.multi_agent]\nlimit = 2\n",
               "[[skills.config]]\nenabled = true\n[features] # mine\nhooks = true\nweb = true\n[features.multi_agent]\nlimit = 2\n"),
              ("[ features ]\r\nweb = true\r\n", "[ features ]\r\nhooks = true\r\nweb = true\r\n"),
              ("note = '''\n[features]\n'''\n[\"features\"]", "note = '''\n[features]\n'''\n[\"features\"]\nhooks = true"),
          ])
    func connectInsertsTheFlagUnderTheUsersFeaturesHeader(toml: String, expected: String) async throws {
        try Data(toml.utf8).write(to: dir.appendingPathComponent("config.toml"))

        let (installer, hooks, flag) = try await connectCodex()

        let connected = try Data(contentsOf: flag)
        #expect(connected.starts(with: Data(expected.utf8)))
        try await installer.installProvider(named: "codex")
        #expect(try Data(contentsOf: flag) == connected)

        try await installer.uninstallProvider(named: "codex")

        let remaining = try Data(contentsOf: flag)
        #expect(remaining.starts(with: Data(expected.utf8)))
        #expect(!String(decoding: remaining, as: UTF8.self).contains("[hooks.state.\"\(hooks.path):"))
    }

    @Test(.bug(id: "codex-connect-valid-toml", "A CRLF file ending in an empty trust table kept Codex from being connected"))
    func connectFillsATrustTableLeftEmptyAtTheEndOfACRLFFile() async throws {
        try Data("[features]\r\nhooks = true\r\n".utf8).write(to: dir.appendingPathComponent("config.toml"))
        let (installer, _, flag) = try await connectCodex()
        let written = try String(contentsOf: flag, encoding: .utf8)
        let hash = try #require(written.range(of: "\r\ntrusted_hash", options: .backwards))
        try Data(written[..<hash.lowerBound].utf8).write(to: flag)

        try await installer.installProvider(named: "codex")

        let repaired = try String(contentsOf: flag, encoding: .utf8)
        #expect(repaired.hasPrefix(written[..<hash.upperBound]))
    }

    @Test(.bug(id: "codex-connect-disabled-hook", "A hook disabled inside Codex left the switch reading connected"),
          arguments: ["codex-cli 0.149.1", "codex-cli 0.128.0"])
    func connectIsRefusedWhileCodexHasOurHookDisabled(codexVersion: String) async throws {
        let (_, hooks, flag) = try await connectCodex()
        var config = try String(contentsOf: flag, encoding: .utf8)
        let header = try #require(config.range(of: "\"]\n"))
        config.insert(contentsOf: "enabled = false\n", at: header.upperBound)
        try Data(config.utf8).write(to: flag)
        let spec = codexSpec(featureFlagPath: flag.path, managesHookTrust: true)
        let installer = makeCoordinator(providers: [spec], codexVersionProbe: { codexVersion })
        let files = [hooks, flag, manifestURL]
        let previous = try files.map { try Data(contentsOf: $0) }

        await #expect(throws: HookInstaller.InstallError.userDisabledManagedCodexHook) {
            try await installer.installProvider(named: "codex")
        }
        #expect(try files.map { try Data(contentsOf: $0) } == previous)

        try await installer.uninstallProvider(named: "codex")
        try await installer.installProvider(named: "codex")
        #expect(try #require(HookManifestJournal.load(url: manifestURL)).entries.map(\.provider) == ["codex"])
    }

    /// Ways `config.toml` turns one of our handlers off.
    enum HandlerOff: Sendable, CaseIterable {
        case plain, respelled, dotted, inline, besideTheUsersHookTable

        /// The trust entry is respelled with the handler, in a form the trust check does not read.
        var respellsTrust: Bool { self == .dotted || self == .inline }

        /// `config`, as connecting left it, with the handler of `key` turned off.
        func apply(to config: String, key: String) throws -> String {
            let header = try #require(config.range(of: "[hooks.state.\"\(key)\"]\n"))
            var edited = config
            switch self {
            case .plain:
                edited.insert(contentsOf: "enabled = false\n", at: header.upperBound)
            case .respelled:
                edited.insert(contentsOf: "\"enabled\" = false # off\n", at: header.upperBound)
            case .dotted:
                // The trust line that follows the header becomes a dotted key of `[hooks.state]` too.
                edited.replaceSubrange(header, with: "[hooks.state]\n\"\(key)\".enabled = false\n\"\(key)\".")
            case .inline:
                let hashEnd = try #require(edited.range(of: "\n", range: header.upperBound..<edited.endIndex))
                edited.insert(contentsOf: " }", at: hashEnd.lowerBound)
                edited.replaceSubrange(header, with: "[hooks.state]\n\"\(key)\" = { enabled = false, ")
            case .besideTheUsersHookTable:
                edited.insert(contentsOf: "enabled = false\n", at: header.upperBound)
                edited = "[[hooks.PreToolUse]]\nmatcher = \"Bash\"\n" + edited
            }
            return edited
        }
    }

    /// Codex connected, then our first handler turned off in `config.toml`.
    private func connectCodexAndTurnOneHandlerOff(
        _ spelling: HandlerOff
    ) async throws -> (installer: HookInstaller, hooks: URL, config: URL, connected: String, turnedOff: String) {
        let (installer, hooks, flag) = try await connectCodex()
        let connected = try String(contentsOf: flag, encoding: .utf8)
        let turnedOff = try spelling.apply(to: connected, key: "\(hooks.path):permission_request:0:0")
        try Data(turnedOff.utf8).write(to: flag)
        return (installer, hooks, flag, connected, turnedOff)
    }

    /// The spellings that respell the trust entry too are left out: the trust check reports those on its own.
    @Test(.bug(id: "codex-disabled-hook-reads-as-connected", "A hook turned off in Codex left the check healthy"),
          arguments: HandlerOff.allCases.filter { !$0.respellsTrust })
    func aHandlerTurnedOffInCodexIsNotReportedHealthy(_ spelling: HandlerOff) async throws {
        let connection = try await connectCodexAndTurnOneHandlerOff(spelling)

        let report = await connection.installer.startupHealthCheck(consentedProviders: ["codex"])

        #expect(try #require(report.entries.first).status != .healthy)
    }

    @Test(.bug(id: "codex-disabled-hook-reads-as-connected", "A patrol must leave a hook turned off in Codex off"),
          arguments: HandlerOff.allCases)
    func patrolsReportAHandlerTurnedOffInCodexWithoutWritingUntilItIsBackOn(_ spelling: HandlerOff) async throws {
        let (installer, hooks, flag, connected, turnedOff) = try await connectCodexAndTurnOneHandlerOff(spelling)
        let originalHooks = try Data(contentsOf: hooks)
        func patrol() async throws -> HookMaintenance {
            try #require(await installer.maintainHooks(consentedProviders: ["codex"], startup: false, during: .init()))
        }

        for _ in 0..<3 {
            let round = try await patrol()
            guard case .failed(HookInstaller.InstallError.userDisabledManagedCodexHook)? = round.providers["codex"] else {
                Issue.record("expected the turned-off hook, got \(String(describing: round.providers["codex"]))")
                return
            }
            #expect(round.unhealthy.isEmpty)
            #expect(try Data(contentsOf: hooks) == originalHooks)
            #expect(try Data(contentsOf: flag) == Data(turnedOff.utf8))
        }

        // Turned on again: Codex sets `enabled = true` or drops the line. A spelling that carries the trust entry goes back
        // as a whole.
        let turnedOn = spelling.respellsTrust ? connected : turnedOff.replacingOccurrences(of: "= false", with: "= true")
        try Data(turnedOn.utf8).write(to: flag)
        let healthy = try await patrol()

        guard case .unchanged? = healthy.providers["codex"] else {
            Issue.record("expected a healthy round, got \(String(describing: healthy.providers["codex"]))")
            return
        }
        #expect(healthy.unhealthy.isEmpty)
        #expect(try Data(contentsOf: flag) == Data(turnedOn.utf8))
    }

    @Test(.bug(id: "codex-third-party-setting-after-reorder",
               "The disabled setting no longer follows a third-party handler added after our own"),
          arguments: [false, true])
    func anotherToolsDisabledHandlerStaysDisabledAcrossMaintenance(disconnect: Bool) async throws {
        let (installer, hooks, flag) = try await connectCodex()
        var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: hooks)) as? [String: Any])
        var events = try #require(root["hooks"] as? [String: Any])
        let ours = try #require(events["PermissionRequest"] as? [Any])
        try #require(ours.count == 1)
        let others = disconnect ? ["tool-a"] : ["tool-a", "tool-b"]
        events["PermissionRequest"] = ours + others.map { ["hooks": [["type": "command", "command": $0]]] }
        root["hooks"] = events
        try JSONSerialization.data(withJSONObject: root).write(to: hooks)
        func disabled(_ index: Int) -> String {
            "[hooks.state.\"\(hooks.path):permission_request:\(index):0\"]\nenabled = false\n"
        }
        let initial = try String(contentsOf: flag, encoding: .utf8)
        try Data((initial + "\n" + disabled(1)).utf8).write(to: flag)

        if disconnect {
            try await installer.uninstallProvider(named: "codex")
        } else {
            _ = await installer.maintainHooks(consentedProviders: ["codex"], startup: true, during: .init())
        }

        let result = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: hooks)) as? [String: Any])
        let updatedEvents = try #require(result["hooks"] as? [String: Any])
        let groups = try #require(updatedEvents["PermissionRequest"] as? [[String: Any]])
        let commands = try groups.map { group in
            try #require((group["hooks"] as? [[String: Any]])?.first?["command"] as? String)
        }
        let index = try #require(commands.firstIndex(of: "tool-a"))
        let text = try String(contentsOf: flag, encoding: .utf8)
        #expect(text.contains(disabled(index)))
        #expect(text.ranges(of: "enabled = false").count == 1)
        if disconnect {
            #expect(commands == ["tool-a"])
            try await installer.installProvider(named: "codex")
            #expect(try String(contentsOf: flag, encoding: .utf8).contains(disabled(index)))
        } else {
            #expect(Array(commands.dropFirst()) == others)
            try await installer.installProvider(named: "codex")
        }
    }

    @Test(.bug(id: "codex-third-party-setting-after-reorder",
               "Disconnecting left the next tools' trust at their old group and handler indices"))
    func disconnectKeepsTheTrustOfEachSurvivingHandler() async throws {
        let (installer, hooks, flag) = try await connectCodex()
        var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: hooks)) as? [String: Any])
        var events = try #require(root["hooks"] as? [String: Any])
        var groups = try #require(events["Stop"] as? [[String: Any]])
        let ours = try #require(groups[0]["hooks"] as? [[String: Any]])
        let external: [String: Any] = ["type": "command", "command": "other-tool"]
        groups[0]["hooks"] = ours + [external]
        groups.append(["hooks": ours])
        groups.append(["hooks": [external, external]])
        groups.append(["hooks": [external]])
        events["Stop"] = groups
        root["hooks"] = events
        try JSONSerialization.data(withJSONObject: root).write(to: hooks)
        let prefix = "\(hooks.path):stop:"
        func state(_ position: String, _ name: String) -> String {
            "[hooks.state.\"\(prefix)\(position)\"] # \(name)\ntrusted_hash = \"sha256:\(name)\"\n"
        }
        let original = try String(contentsOf: flag, encoding: .utf8)
        let states = state("0:1", "a") + state("2:0", "b") + state("2:1", "c") + state("3:0", "d")
        try Data((original + "\n" + states).utf8).write(to: flag)

        try await installer.uninstallProvider(named: "codex")

        let expected = state("0:0", "a") + state("1:0", "b") + state("1:1", "c") + state("2:0", "d")
        #expect(try String(contentsOf: flag, encoding: .utf8).hasSuffix(expected))
        try await installer.installProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8).contains(expected))
    }

    @Test(.bug(id: "codex-third-party-setting-after-reorder",
               "Moving state onto a retained user table would duplicate the destination key"))
    func disconnectLeavesBothFilesAloneWhenAnotherToolsNewSlotHasUnrelatedSettings() async throws {
        let (installer, hooks, flag) = try await connectCodex()
        var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: hooks)) as? [String: Any])
        var events = try #require(root["hooks"] as? [String: Any])
        let ours = try #require(events["Stop"] as? [Any])
        events["Stop"] = ours + [["hooks": [["type": "command", "command": "other-tool"]]]]
        root["hooks"] = events
        let originalHooks = try JSONSerialization.data(withJSONObject: root)
        try originalHooks.write(to: hooks)
        var text = try String(contentsOf: flag, encoding: .utf8)
        let header = try #require(text.range(of: "[hooks.state.\"\(hooks.path):stop:0:0\"]\n"))
        text.insert(contentsOf: "model = 'mine'\n", at: header.upperBound)
        text += "\n[hooks.state.\"\(hooks.path):stop:1:0\"]\nenabled = false\n"
        try Data(text.utf8).write(to: flag)

        await #expect(throws: HookInstaller.InstallError.unsupportedConfiguration) {
            try await installer.uninstallProvider(named: "codex")
        }
        #expect(try Data(contentsOf: hooks) == originalHooks)
        #expect(try Data(contentsOf: flag) == Data(text.utf8))
    }

    @Test(.bug(id: "codex-disabled-hook-reads-as-connected", "Reapplying the hooks must not turn one back on"))
    func theLaunchRepairKeepsAHandlerOffThatAnotherToolsHookWouldMove() async throws {
        let (installer, hooks, flag, _, turnedOff) = try await connectCodexAndTurnOneHandlerOff(.plain)
        var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: hooks)) as? [String: Any])
        var events = try #require(root["hooks"] as? [String: Any])
        let ours = try #require(events["PermissionRequest"] as? [Any])
        events["PermissionRequest"] = ours + [["hooks": [["type": "command", "command": "other-tool"]]]]
        root["hooks"] = events
        try JSONSerialization.data(withJSONObject: root).write(to: hooks)
        let originalHooks = try Data(contentsOf: hooks)

        await #expect(throws: HookInstaller.InstallError.userDisabledManagedCodexHook) {
            try await installer.installProvider(named: "codex")
        }
        _ = await installer.maintainHooks(consentedProviders: ["codex"], startup: true, during: .init())

        #expect(try Data(contentsOf: hooks) == originalHooks)
        #expect(try Data(contentsOf: flag) == Data(turnedOff.utf8))
    }

    @Test
    func anotherToolsHandlerTurnedOffInCodexLeavesOurConnectionHealthy() async throws {
        let flag = dir.appendingPathComponent("config.toml")
        let spec = codexSpec(featureFlagPath: flag.path, managesHookTrust: true)
        try Data(#"{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"other-tool"}]}]}}"#.utf8)
            .write(to: URL(fileURLWithPath: spec.configPath))
        try Data("[hooks.state.\"\(spec.configPath):pre_tool_use:0:0\"]\nenabled = false\n".utf8).write(to: flag)
        let installer = makeCoordinator(providers: [spec], codexVersionProbe: { "codex-cli 0.149.1" })

        try await installer.installProvider(named: "codex")

        let report = await installer.startupHealthCheck(consentedProviders: ["codex"])
        #expect(try #require(report.entries.first).status == .healthy)
    }

    @Test(.bug(id: "codex-disabled-preflight", "Disabled hooks must leave both provider files untouched"),
          arguments: HookInstallerTests.unrelatedTOML)
    func connectRespectsDisabledHooksAmongUnrelatedTOML(_ toml: String) async throws {
        let flag = dir.appendingPathComponent("config.toml")
        let spec = codexSpec(featureFlagPath: flag.path, managesHookTrust: true)
        let disabled = ["[features]", "hooks = false", "[[later]]", "note = \"\"\"", "hooks = true", "\"\"\"", ""]
        let original = Data((toml + disabled.joined(separator: toml.contains("\r\n") ? "\r\n" : "\n")).utf8)
        try original.write(to: flag)
        let installer = makeCoordinator(providers: [spec], codexVersionProbe: { "codex-cli 0.149.1" })

        await #expect(throws: HookInstaller.InstallError.userDisabledCodexHooks) {
            try await installer.installProvider(named: "codex")
        }

        #expect(try Data(contentsOf: flag) == original)
        #expect(!FileManager.default.fileExists(atPath: spec.configPath))
    }

    @Test(.bug(id: "codex-disabled-preflight", "Disabled hooks must leave both provider files untouched"),
          arguments: ["[features] # flags\nhooks = false # disabled\n", "hooks = false\n",
                      "[features]\nhooks = true\nhooks = false\n", "features.hooks = false\n", "not toml",
                      "[features]\n\"hooks\" = false\n", "features = { hooks = true }\n", "features = { web = true }\n", "[[features]]\n",
                      "[features]\nhooks.x = true\n", "[features.hooks]\n", "[[hooks.PreToolUse]]\n",
                      "hooks.state = {}\n", "\"a\\/b\" = 1\n", "\"a\\uD800\" = 1\n", "a = 1\u{A0}\n", "[[t]]\na = 1\na = 2\n", "[t]\n[t]\n",
                      "note = \"\"\"\nunfinished\n", "note = \"unfinished\n"])
    func ambiguousOrDisabledConfigPreventsAllHookWrites(_ text: String) async throws {
        let flag = dir.appendingPathComponent("config.toml")
        let spec = codexSpec(featureFlagPath: flag.path)
        let original = Data(text.utf8)
        try original.write(to: flag)
        let installer = makeCoordinator(providers: [spec])
        await #expect(throws: (any Error).self) { try await installer.installProvider(named: "codex") }
        #expect(try Data(contentsOf: flag) == original)
        #expect(!FileManager.default.fileExists(atPath: spec.configPath))
    }

    @Test(.bug(id: "codex-hook-table", "Comments and other tables lost user settings during repair"))
    func repairPreservesOtherTablesAndBacksUpBothFiles() async throws {
        let flag = dir.appendingPathComponent("config.toml")
        let spec = codexSpec(featureFlagPath: flag.path)
        let json = URL(fileURLWithPath: spec.configPath)
        let original = "[features] # flags\n[tools]\nhooks_path = \"abc#def\"\nhooks = false\n"
        try Data(original.utf8).write(to: flag)
        try Data("{}".utf8).write(to: json)
        let installer = makeCoordinator(providers: [spec])
        try await installer.installProvider(named: "codex")
        try await installer.installProvider(named: "codex")
        #expect(try String(contentsOf: flag, encoding: .utf8) ==
                original.replacingOccurrences(of: "# flags", with: "# flags\nhooks = true"))
        #expect(try Data(contentsOf: flag.appendingPathExtension("slashvibe-backup")) == Data(original.utf8))
        #expect(try Data(contentsOf: json.appendingPathExtension("slashvibe-backup")) == Data("{}".utf8))
    }

    @Test(.bug(id: "hooks-unreadable", "A broken third-party file was treated as empty"))
    func invalidJSONOrFailedBackupCannotReplaceExistingFiles() async throws {
        let flag = dir.appendingPathComponent("config.toml")
        let spec = codexSpec(featureFlagPath: flag.path)
        let json = URL(fileURLWithPath: spec.configPath)
        let installer = makeCoordinator(providers: [spec])
        try Data("{".utf8).write(to: json)
        await #expect(throws: (any Error).self) { try await installer.installProvider(named: "codex") }
        #expect(try Data(contentsOf: json) == Data("{".utf8))
        try Data("{}".utf8).write(to: json)
        try Data("# flags".utf8).write(to: flag)
        try FileManager.default.createDirectory(at: flag.appendingPathExtension("slashvibe-backup"),
                                                withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await installer.installProvider(named: "codex") }
        #expect(try Data(contentsOf: json) == Data("{}".utf8))
        #expect(try Data(contentsOf: flag) == Data("# flags".utf8))
    }

    /// Hooks turned off in `config.toml` after Codex was connected: Codex runs none of them although `hooks.json` is complete.
    /// The check must not read as healthy, or the row says connected while no event arrives. The repair gives the reason and leaves
    /// the user's file alone; the next round after the line is removed connects again.
    @Test(.bug(id: "codex-hooks-turned-off-after-connecting-reads-as-healthy", "the check compared hooks.json only"))
    func hooksTurnedOffAfterConnectingAreReportedUntilTheUserRemovesTheLine() async throws {
        let flagURL = dir.appendingPathComponent("codex-config.toml")
        let codex = codexSpec(featureFlagPath: flagURL.path, managesHookTrust: true)
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })
        _ = try await coordinator.installProvider(named: "codex")
        let connected = try String(contentsOf: flagURL, encoding: .utf8)
        let turnedOff = connected.replacingOccurrences(of: "hooks = true", with: "hooks = false")
        #expect(turnedOff != connected)
        try turnedOff.write(to: flagURL, atomically: true, encoding: .utf8)

        let report = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        let refused = try await coordinator.reconcileHealthReport(report)

        guard case .failed(HookInstaller.InstallError.userDisabledCodexHooks) = try #require(refused["codex"]) else {
            Issue.record("expected userDisabledCodexHooks, got \(String(describing: refused["codex"]))")
            return
        }
        #expect(try String(contentsOf: flagURL, encoding: .utf8) == turnedOff)

        try connected.replacingOccurrences(of: "hooks = true\n", with: "").write(to: flagURL, atomically: true, encoding: .utf8)
        let retried = try await coordinator.reconcileHealthReport(
            await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        )

        guard case .connected(trustPending: nil) = try #require(retried["codex"]) else {
            Issue.record("expected a connection, got \(String(describing: retried["codex"]))")
            return
        }
        #expect(try String(contentsOf: flagURL, encoding: .utf8).contains("hooks = true"))
    }

    /// Codex connected, then the flag that connecting wrote replaced by `lines`.
    private func connectCodexAndReplaceTheFlag(
        with lines: String
    ) async throws -> (installer: HookInstaller, hooks: URL, config: URL, connected: String) {
        let (installer, hooks, flag) = try await connectCodex()
        let connected = try String(contentsOf: flag, encoding: .utf8)
        try replacingTheFlag(in: connected, with: lines).write(to: flag, atomically: true, encoding: .utf8)
        return (installer, hooks, flag, connected)
    }

    private func replacingTheFlag(in connected: String, with lines: String) throws -> String {
        let written = try #require(connected.range(of: "[features]\nhooks = true\n"))
        return connected.replacingCharacters(in: written, with: lines)
    }

    /// Connecting again, the launch check and three patrols each refuse with `reason`, count nothing towards switching Codex
    /// off, and write neither file.
    private func expectEveryCheckRefuses(
        with reason: HookInstaller.InstallError, _ installer: HookInstaller, files: [URL],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let previous = try files.map { try Data(contentsOf: $0) }
        await #expect(throws: reason, sourceLocation: sourceLocation) {
            try await installer.installProvider(named: "codex")
        }
        for startup in [true, false, false, false] {
            let round = try #require(await installer.maintainHooks(
                consentedProviders: ["codex"], startup: startup, during: .init()))
            guard case .failed(let error as HookInstaller.InstallError)? = round.providers["codex"] else {
                Issue.record("expected \(reason), got \(String(describing: round.providers["codex"]))",
                             sourceLocation: sourceLocation)
                return
            }
            #expect(error == reason, sourceLocation: sourceLocation)
            #expect(round.unhealthy.isEmpty, sourceLocation: sourceLocation)
        }
        #expect(try files.map { try Data(contentsOf: $0) } == previous, sourceLocation: sourceLocation)
    }

    /// A round, at launch or later, finds Codex in place and writes neither file.
    private func expectCodexInPlace(
        _ installer: HookInstaller, startup: Bool, files: [URL], sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let previous = try files.map { try Data(contentsOf: $0) }
        let round = try #require(await installer.maintainHooks(
            consentedProviders: ["codex"], startup: startup, during: .init()))
        guard case .unchanged? = round.providers["codex"] else {
            Issue.record("expected Codex in place, got \(String(describing: round.providers["codex"]))",
                         sourceLocation: sourceLocation)
            return
        }
        #expect(round.unhealthy.isEmpty, sourceLocation: sourceLocation)
        #expect(try files.map { try Data(contentsOf: $0) } == previous, sourceLocation: sourceLocation)
    }

    @Test(.bug(id: "codex-hooks-off-inline-reads-as-connected", "Hooks turned off in an inline table left the checks healthy"),
          arguments: [
              "features = { hooks = false }\n",
              "\"features\" = { 'hooks' = false }\n",
              "features = { web = true, limits = [1, 2], hooks = false }\n",
              "features = {\n  web = true, # hooks = true, }\n  hooks = false, # off\n}\n",
          ])
    func hooksTurnedOffInAnInlineTableAreReportedUntilTheUserTurnsThemOn(_ lines: String) async throws {
        let (installer, hooks, flag, connected) = try await connectCodexAndReplaceTheFlag(with: lines)

        try await expectEveryCheckRefuses(with: .userDisabledCodexHooks, installer, files: [hooks, flag])

        try replacingTheFlag(in: connected, with: "features = { hooks = true }\n")
            .write(to: flag, atomically: true, encoding: .utf8)
        try await expectCodexInPlace(installer, startup: false, files: [hooks, flag])
    }

    /// The launch check also reapplies our entries, which `prepare` refuses for each of these; Codex is in place all the same.
    @Test(arguments: [
        "features = { hooks = true }\n",
        "features = { web = true, note = \"hooks = false, }\" }\n",
        "features = {\n  web = true, # hooks = false\n}\n",
        "features = { web = true }\n[tools]\nhooks = false\nnot toml\n",
    ])
    func whatOnlyLooksLikeHooksTurnedOffLeavesCodexConnected(_ lines: String) async throws {
        let (installer, hooks, flag, _) = try await connectCodexAndReplaceTheFlag(with: lines)

        for startup in [true, false] {
            try await expectCodexInPlace(installer, startup: startup, files: [hooks, flag])
        }
    }

    @Test(.bug(id: "codex-hooks-in-doubt-read-as-connected", "A flag that could not be read left the checks healthy"),
          arguments: [
              "[features]\nhooks = \"no\"\n",
              "[features]\nhooks true\n",
              "[features.hooks]\nenabled = false\n",
              "features = { hooks = false web = true }\n",
              "features = { web = true,, hooks = true }\n",
              "[features]\nhooks = true\n[tools\n",
              // Takes in the rest of the file.
              "[features]\nhooks = true\n[tools]\nroots = [\n",
          ])
    func hooksLeftInDoubtAreReportedAsUnknownUntilTheFileCanBeRead(_ lines: String) async throws {
        let (installer, hooks, flag, connected) = try await connectCodexAndReplaceTheFlag(with: lines)

        try await expectEveryCheckRefuses(with: .codexHooksUnknown, installer, files: [hooks, flag])

        try connected.write(to: flag, atomically: true, encoding: .utf8)
        try await expectCodexInPlace(installer, startup: false, files: [hooks, flag])
    }

    @Test(.bug(id: "codex-handler-flag-table", "A trusted handler with a table for enabled appeared connected"),
          arguments: ["enabled = { flag = false }", "enabled.flag = false", "[handler.enabled]\nflag = true",
                      "[[handler.enabled]]"])
    func aTableForOurHandlersEnabledFlagLeavesItsStatusUnknown(_ spelling: String) async throws {
        let (installer, hooks, flag) = try await connectCodex()
        let connected = try String(contentsOf: flag, encoding: .utf8)
        let handler = "hooks.state.\"\(hooks.path):permission_request:0:0\""
        let header = try #require(connected.range(of: "[\(handler)]\n"))
        var config = connected
        if spelling.hasPrefix("[") {
            config += "\n" + spelling.replacingOccurrences(of: "handler", with: handler) + "\n"
        } else {
            config.insert(contentsOf: spelling + "\n", at: header.upperBound)
        }
        try Data(config.utf8).write(to: flag)

        try await expectEveryCheckRefuses(with: .codexHooksUnknown, installer, files: [hooks, flag])

        try Data((connected + "\n[hooks.state.other.enabled]\nflag = false\n").utf8).write(to: flag)
        try await expectCodexInPlace(installer, startup: false, files: [hooks, flag])
    }

    @Test(.bug(id: "codex-hooks-preserve-crlf", "Uninstall could erase the configuration after a trust table"))
    func uninstallKeepsIndentedUserTablesAndComments() async throws {
        let flag = dir.appendingPathComponent("config.toml")
        let spec = codexSpec(featureFlagPath: flag.path, managesHookTrust: true)
        let installer = makeCoordinator(providers: [spec], codexVersionProbe: { "codex-cli 0.149.1" })
        try Data("[features] # mine\r\nhooks = true\r\n".utf8).write(to: flag)
        try await installer.installProvider(named: "codex")
        let config = try String(contentsOf: flag, encoding: .utf8)
        let other = "# User notes\r\n  [tools]\r\nhooks_path = \"custom\"\r\n"
        try Data((config + other).utf8).write(to: flag)
        try await installer.uninstallProvider(named: "codex")
        let remaining = try String(contentsOf: flag, encoding: .utf8)
        #expect(remaining.hasSuffix(other))
        #expect(!remaining.contains("trusted_hash"))
    }

    /// Each snippet is valid TOML both at the root, ahead of what the app wrote, and again under a table after it.
    @Test(.bug(id: "codex-disconnect-multiline-config", "Multi-line or dotted user settings kept Codex from being turned off"),
          arguments: [
              "matrix = [\n[1, 2], # first ] row\n  [3, 4],\n]\n",
              "instructions = \"\"\"\n# kept [\n[not.a.table]\nsay \\\"now\nquote: \"done\"\"\"\"\n",
              "prompt = '''\n[features]\nhooks = false # kept\n'''\n",
              "tui.theme = \"dark\"\n",
              "[[history]]\nname = \"local\"\n",
              "args = [\r\n  \"-l\",\r\n]\r\n",
          ])
    func disconnectSucceedsAndKeepsUserTOML(_ snippet: String) async throws {
        let (installer, hooks, flag) = try await connectCodex()
        let newline = snippet.contains("\r\n") ? "\r\n" : "\n"
        let written = try String(contentsOf: flag, encoding: .utf8).replacingOccurrences(of: "\n", with: newline)
        let before = Data(snippet.utf8)
        let after = Data(("[mine]" + newline + snippet).utf8)
        try (before + Data(written.utf8) + after).write(to: flag)

        try await installer.uninstallProvider(named: "codex")

        let remaining = try Data(contentsOf: flag)
        #expect(remaining.starts(with: before))
        #expect(remaining.suffix(after.count) == after)
        #expect(!String(decoding: remaining, as: UTF8.self).contains("trusted_hash"))
        let hooksLeft = FileManager.default.contents(atPath: hooks.path) ?? Data()
        #expect(!String(decoding: hooksLeft, as: UTF8.self).contains("# slashvibe-"))
        #expect(try #require(HookManifestJournal.load(url: manifestURL)).entries.isEmpty)
    }

    @Test(.bug(id: "codex-disconnect-multiline-config", "A hook disabled inside Codex kept Codex from being turned off"))
    func disconnectRemovesTrustTablesThatCodexMarkedDisabled() async throws {
        let (installer, _, flag) = try await connectCodex()
        let written = try String(contentsOf: flag, encoding: .utf8)
        try Data(written.replacingOccurrences(of: "\"]\n", with: "\"]\nenabled = false\n").utf8).write(to: flag)

        try await installer.uninstallProvider(named: "codex")

        let remaining = try String(contentsOf: flag, encoding: .utf8)
        #expect(!remaining.contains("hooks.state"))
        #expect(!remaining.contains("enabled"))
        #expect(!remaining.contains("trusted_hash"))
    }

    @Test(.bug(id: "codex-disconnect-multiline-config", "A setting appended under a trust table must keep its table"))
    func disconnectKeepsASettingAppendedUnderTheLastTrustTable() async throws {
        let (installer, _, flag) = try await connectCodex()
        let written = try String(contentsOf: flag, encoding: .utf8)
        let header = try String(#require(written.split(separator: "\n").last { $0.hasPrefix("[hooks.state.") }))
        try Data((written + "model = \"mine\"\n").utf8).write(to: flag)

        try await installer.uninstallProvider(named: "codex")

        let remaining = try String(contentsOf: flag, encoding: .utf8)
        #expect(remaining.hasSuffix(header + "\nmodel = \"mine\"\n"))
        #expect(remaining.ranges(of: "[hooks.state.").count == 1)
        #expect(!remaining.contains("trusted_hash"))
    }

    @Test(.bug(id: "codex-disconnect-multiline-config", "An unreadable config.toml must not be half edited"))
    func disconnectFailsAndChangesNothingWhenConfigTOMLIsCutOff() async throws {
        let (installer, hooks, flag) = try await connectCodex()
        try (Data(contentsOf: flag) + Data("note = \"\"\"\nunfinished\n".utf8)).write(to: flag)
        let files = [hooks, flag, manifestURL]
        let previous = try files.map { try Data(contentsOf: $0) }

        await #expect(throws: (any Error).self) { try await installer.uninstallProvider(named: "codex") }

        #expect(try files.map { try Data(contentsOf: $0) } == previous)
    }

    @Test(.bug(id: "codex-disconnect-broken-hooks", "A broken hooks.json without managed entries kept Codex from being turned off"),
          arguments: ["", "{", "{\"hooks\": {}} mine"])
    func disconnectSucceedsOverBrokenHooksJSONWithoutManagedEntries(_ contents: String) async throws {
        let (installer, hooks, _) = try await connectCodex()
        try Data(contents.utf8).write(to: hooks)

        try await installer.uninstallProvider(named: "codex")

        #expect(try Data(contentsOf: hooks) == Data(contents.utf8))
        #expect(try #require(HookManifestJournal.load(url: manifestURL)).entries.isEmpty)
    }

    enum HooksDamage: Sendable, CaseIterable {
        case truncated
        case trailingText
    }

    @Test(.bug(id: "codex-disconnect-broken-hooks", "An off switch must not sit in front of hooks that can come back"),
          arguments: HooksDamage.allCases)
    func disconnectFailsAndChangesNothingWhileBrokenHooksJSONHoldsManagedEntries(damage: HooksDamage) async throws {
        let (installer, hooks, flag) = try await connectCodex()
        var broken = try Data(contentsOf: hooks)
        switch damage {
        case .truncated:
            let marker = try #require(broken.range(of: Data("# slashvibe-".utf8)))
            broken = broken.prefix(upTo: marker.upperBound)
        case .trailingText:
            broken += Data("}".utf8)
        }
        try broken.write(to: hooks)
        let files = [hooks, flag, manifestURL]
        let previous = try files.map { try Data(contentsOf: $0) }

        await #expect(throws: (any Error).self) { try await installer.uninstallProvider(named: "codex") }

        #expect(try files.map { try Data(contentsOf: $0) } == previous)
    }

    @Test(.bug(id: "hook-manifest-rollback", "A failed journal write left provider files partially installed"),
          arguments: [true, false])
    func journalFailureRollsBackBothCodexFiles(repair: Bool) async throws {
        let flag = dir.appendingPathComponent("config.toml")
        let spec = codexSpec(featureFlagPath: flag.path)
        try Data("# mine".utf8).write(to: flag)
        let blocked = dir.appendingPathComponent("not-a-directory")
        try Data().write(to: blocked)
        let installer = HookInstaller(relayBundledURL: bundledRelayURL, relayDestinationURL: relayURL,
            manifestURL: blocked.appendingPathComponent("journal"), providers: [spec], slashvibeVersion: "test")
        if repair {
            let report = await installer.startupHealthCheck(consentedProviders: ["codex"])
            await #expect(throws: (any Error).self) { try await installer.reconcileHealthReport(report) }
        } else {
            await #expect(throws: (any Error).self) { try await installer.installProvider(named: "codex") }
        }
        #expect(try Data(contentsOf: flag) == Data("# mine".utf8))
        #expect(!FileManager.default.fileExists(atPath: spec.configPath))
    }

    /// Trust entries: after install they are written to the hooks.state subtable; repeated installs update in place without duplicating subtables.
    @Test
    func installWritesCodexTrustEntriesIdempotently() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })

        _ = try await coordinator.installProvider(named: "codex")
        let first = try String(contentsOf: URL(fileURLWithPath: flagPath), encoding: .utf8)
        let expectedKey = "\(codex.configPath):session_start:0:0"
        #expect(first.contains("[hooks.state.\"\(expectedKey)\"]"))

        _ = try await coordinator.installProvider(named: "codex")
        let second = try String(contentsOf: URL(fileURLWithPath: flagPath), encoding: .utf8)
        #expect(second.ranges(of: "[hooks.state.\"\(expectedKey)\"]").count == 1)
    }

    enum TrustDamage: Sendable, CaseIterable {
        case staleHash
        case wipedEntries
    }

    /// The two forms of trust invalidation (stale hash / entry wiped as a whole) are reported as drift by the health check
    /// (hooks.json itself has no drift); reconcile reinstall repairs — config.toml gets the trust
    /// entry backfilled in place; in the stale form hooks.json is not written back; after the repair a further reconcile does not write back.
    @Test(arguments: TrustDamage.allCases)
    func trustDamageReportsDriftAndReconcileHeals(damage: TrustDamage) async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })
        let key = "\(codex.configPath):session_start:0:0"
        switch damage {
        case .staleHash:
            try installConfigToDisk(codex)
            try HookManifestJournal.save(
                .init(version: 1, slashvibeVersion: "test", installedAt: Date(), entries: [try manifestEntry(for: codex)]),
                url: manifestURL
            )
            try "[hooks.state.\"\(key)\"]\ntrusted_hash = \"sha256:stale\"\n"
                .write(to: URL(fileURLWithPath: flagPath), atomically: true, encoding: .utf8)
        case .wipedEntries:
            _ = try await coordinator.installProvider(named: "codex")
            // wipe: config.toml is rewritten and all trust entries are gone
            try "# rewritten by third party\n".write(to: URL(fileURLWithPath: flagPath), atomically: true, encoding: .utf8)
        }

        let report = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        guard case .drift(let detail) = try #require(report.entries.first).status else {
            Issue.record("expected drift for damaged trust entries")
            return
        }
        #expect(detail.missingEvents == ["codexTrust"])
        let hooksBefore = try #require(FileManager.default.contents(atPath: codex.configPath))

        try await coordinator.reconcileHealthReport(report)

        let config = try String(contentsOf: URL(fileURLWithPath: flagPath), encoding: .utf8)
        #expect(!config.contains("sha256:stale"))
        #expect(config.contains("[hooks.state.\"\(key)\"]"))
        if case .staleHash = damage {
            // Reinstall touches only config.toml: hooks.json is not written back because of it.
            #expect(FileManager.default.contents(atPath: codex.configPath) == hooksBefore)
        }

        // Recheck health after repair; another reconcile does not rewrite config.toml.
        let healed = try #require(FileManager.default.contents(atPath: flagPath))
        let after = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        #expect(after.entries.first?.status == .healthy)
        try await coordinator.reconcileHealthReport(after)
        #expect(FileManager.default.contents(atPath: flagPath) == healed)
    }

    /// When the version gate blocks, the install ends as "trust pending": the health check reads healthy (no drift patrol,
    /// otherwise the repair could never succeed and the consecutive-failure count would push monitoring into the auto-off loop); while the version gate still blocks,
    /// reconcile restates the failure and the marker stays. After codex passes the version gate, a healthy reconcile's trust
    /// restatement succeeds and the manifest's pending marker is cleared; from then on a third party wiping the trust entry is caught by the patrol again.
    @Test
    func trustPendingLifecycleExemptsDriftThenClearsAfterUpgrade() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let probe = VersionProbeStub()
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { probe.output })
        probe.output = "codex-cli 0.128.0\n"
        _ = try await coordinator.installProvider(named: "codex")

        let report = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        #expect(report.entries.first?.status == .healthy)
        #expect(HookManifestJournal.load(url: manifestURL)?.entries.first?.trustPendingReason != nil)

        try await coordinator.reconcileHealthReport(report)
        #expect(HookManifestJournal.load(url: manifestURL)?.entries.first?.trustPendingReason != nil)

        probe.output = "codex-cli 0.149.1\n"
        let healthy = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        #expect(healthy.entries.first?.status == .healthy)
        try await coordinator.reconcileHealthReport(healthy)
        #expect(HookManifestJournal.load(url: manifestURL)?.entries.first?.trustPendingReason == nil)
        let config = try String(contentsOf: URL(fileURLWithPath: flagPath), encoding: .utf8)
        #expect(config.contains("[hooks.state."))

        try "# rewritten by third party\n".write(to: URL(fileURLWithPath: flagPath), atomically: true, encoding: .utf8)
        let drift = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        guard case .drift(let detail) = try #require(drift.entries.first).status else {
            Issue.record("expected drift after trust wipe post-unpend")
            return
        }
        #expect(detail.missingEvents == ["codexTrust"])
    }

    /// The catalog changed an entry the health check does not compare — a hook's timeout. The install still reads healthy, and
    /// reconcile brings the entry to the catalog; the trust entries are recomputed from the rewritten file, so health stays clean.
    @Test
    func aHealthyInstallTakesAChangedCatalogEntryOnReconcile() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let version: @Sendable () -> String? = { "codex-cli 0.149.1" }
        // The app version before the catalog change installs with the earlier timeout.
        let earlierEvents = HookConfigInstaller.codexManagedEvents.map { event in
            ManagedHookEvent(eventName: event.eventName, matcher: event.matcher, timeout: 45, blocking: event.blocking)
        }
        let earlier = HookInstaller.ProviderSpec(
            provider: "codex",
            configPath: dir.appendingPathComponent("codex-hooks.json").path,
            socketPath: "/tmp/test-codex-cli.sock",
            managedEvents: earlierEvents,
            format: .grouped,
            featureFlagPath: flagPath,
            managesHookTrust: true
        )
        _ = try await makeCoordinator(providers: [earlier], codexVersionProbe: version).installProvider(named: "codex")

        // The next app version carries the changed catalog over the same files.
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: version)
        let report = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        #expect(report.entries.first?.status == .healthy)

        try await coordinator.reconcileHealthReport(report)

        #expect(try timeouts(ofEvent: "SessionStart", inConfigAt: codex.configPath) == [8])
        #expect(try timeouts(ofEvent: "PermissionRequest", inConfigAt: codex.configPath) == [3600])
        let after = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        #expect(after.entries.first?.status == .healthy)
    }

    /// Uninstall: removes managed entries and trust entries, third-party hooks are kept as is.
    @Test
    func uninstallRemovesManagedEntriesAndTrustKeepsThirdParty() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let thirdPartyGroup: [String: Any] = [
            "matcher": ".*",
            "hooks": [["type": "command", "command": "/bin/other-tool hook", "timeout": 10]] as [Any],
        ]
        let withThirdParty: [String: Any] = ["hooks": ["Stop": [thirdPartyGroup] as [Any]]]
        try JSONSerialization.data(withJSONObject: withThirdParty)
            .write(to: URL(fileURLWithPath: codex.configPath), options: .atomic)
        // The third party's handler is disabled in Codex, which is no reason to refuse ours.
        let theirTrust = "[hooks.state.\"\(codex.configPath):stop:0:0\"]\nenabled = false\n"
        try Data(theirTrust.utf8).write(to: URL(fileURLWithPath: flagPath))

        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })
        _ = try await coordinator.installProvider(named: "codex")
        try await coordinator.uninstallProvider(named: "codex")

        let data = try #require(FileManager.default.contents(atPath: codex.configPath))
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try #require(root["hooks"] as? [String: Any])
        let stopGroups = try #require(hooks["Stop"] as? [[String: Any]])
        #expect(stopGroups.count == 1)
        let command = try #require(
            ((stopGroups[0]["hooks"] as? [[String: Any]])?.first?["command"] as? String)
        )
        #expect(!command.contains("slashvibe"))

        let config = try String(contentsOf: URL(fileURLWithPath: flagPath), encoding: .utf8)
        #expect(config.hasPrefix(theirTrust))
        #expect(config.ranges(of: "[hooks.state.").count == 1)
    }

    @Test(.bug(id: "stale-hook-repair", "An old patrol could restore an uninstalled hook or overwrite another provider's manifest"),
          arguments: [true, false])
    func revokedPatrolCannotReinstallOrForgetAnotherProvider(startup: Bool) async throws {
        let claude = claudeSpec()
        let installer = makeCoordinator(providers: [claude, codexSpec()])
        let pass = AgentMonitoringActivation()
        let url = URL(fileURLWithPath: claude.configPath)
        _ = await installer.maintainHooks(consentedProviders: ["claude"], startup: startup, during: pass)
        try #require(FileManager.default.fileExists(atPath: url.path))
        pass.invalidate()
        try await installer.uninstallProvider(named: "claude")
        try await installer.installProvider(named: "codex")
        try #require(!FileManager.default.fileExists(atPath: url.path))
        let manifest = try Data(contentsOf: manifestURL)
        let result = await installer.maintainHooks(consentedProviders: ["claude"], startup: startup, during: pass)
        #expect(result == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try Data(contentsOf: manifestURL) == manifest)
        let current = await installer.startupHealthCheck(consentedProviders: ["codex"])
        #expect(current.entries.first?.status == .healthy)
    }

    @Test(.bug(id: "hook-uninstall-write-failure", "A failed removal left an active hook behind an off switch"))
    func failedRemovalLeavesTheInstalledEntryForRetry() async throws {
        let spec = claudeSpec()
        let installer = HookInstaller(
            relayBundledURL: bundledRelayURL, relayDestinationURL: relayURL,
            manifestURL: manifestURL, providers: [spec], slashvibeVersion: "test",
            fileManager: DeniedHookRemoval()
        )
        try await installer.installProvider(named: "claude")
        let previous = try Data(contentsOf: manifestURL)
        await #expect(throws: (any Error).self) { try await installer.uninstallProvider(named: "claude") }
        #expect(try Data(contentsOf: manifestURL) == previous)
        #expect(FileManager.default.fileExists(atPath: spec.configPath))
    }

    @Test
    func steadyPatrolLeavesRelayAloneButStartupRefreshesIt() async throws {
        let installer = makeCoordinator(providers: [claudeSpec()])
        try await installer.installProvider(named: "claude")
        let older = Data("previous release".utf8)
        try older.write(to: relayURL)
        let healthy = await installer.maintainHooks(consentedProviders: ["claude"], startup: false, during: .init())
        #expect(healthy?.unhealthy == [])
        #expect(try Data(contentsOf: relayURL) == older)
        _ = await installer.maintainHooks(consentedProviders: ["claude"], startup: true, during: .init())
        #expect(try Data(contentsOf: relayURL) == Data(contentsOf: bundledRelayURL))
    }

    /// Consent filter: a provider without consent does not enter the health report; a missing manifest reports drift only for consenting providers.
    @Test
    func startupHealthCheckOnlyCoversConsentedProviders() async throws {
        let coordinator = makeCoordinator(providers: [codexSpec(), claudeSpec()])

        let emptyConsent = await coordinator.startupHealthCheck(consentedProviders: [])
        #expect(emptyConsent.entries.isEmpty)

        let codexOnly = await coordinator.startupHealthCheck(consentedProviders: ["codex"])
        #expect(codexOnly.entries.map(\.provider) == ["codex"])
    }

    // MARK: - CLI not installed (providerNotPresent)

    enum CLIState: Sendable, CaseIterable {
        case neverInstalled
        case uninstalledWithStaleManifest
    }

    /// CLI not installed = a normal state: install reports no error and writes no config, and the health check reports providerNotPresent
    /// rather than drift. Stale entries in the manifest are reported as CLI-not-installed and removed by reconcile;
    /// a directory that does not exist is not reinstalled; once the user installs the CLI (the directory appears) the bootstrap branch installs automatically.
    @Test(arguments: CLIState.allCases)
    func absentCLIDefersInstallUntilCLIAppears(state: CLIState) async throws {
        let claude = absentCLISpec()
        let configURL = URL(fileURLWithPath: claude.configPath)
        switch state {
        case .neverInstalled:
            break
        case .uninstalledWithStaleManifest:
            try FileManager.default.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try installConfigToDisk(claude)
            try HookManifestJournal.save(
                .init(version: 1, slashvibeVersion: "test", installedAt: Date(), entries: [try manifestEntry(for: claude)]),
                url: manifestURL
            )
            try FileManager.default.removeItem(atPath: configURL.deletingLastPathComponent().path)
        }

        let coordinator = makeCoordinator(providers: [claude])

        if case .neverInstalled = state {
            let outcome = try await coordinator.installProvider(named: "claude")
            #expect(outcome.trustPendingReason == nil)
            #expect(!FileManager.default.fileExists(atPath: claude.configPath))
            #expect(HookManifestJournal.load(url: manifestURL)?.entries.isEmpty ?? true)
        }

        let claudePresent = await coordinator.cliPresent(named: "claude")
        #expect(!claudePresent)
        let report = await coordinator.startupHealthCheck(consentedProviders: ["claude"])
        #expect(report.entries.first?.status == .providerNotPresent)
        try await coordinator.reconcileHealthReport(report)
        #expect(!FileManager.default.fileExists(atPath: claude.configPath))
        #expect(HookManifestJournal.load(url: manifestURL)?.entries.isEmpty ?? true)

        switch state {
        case .neverInstalled:
            // Directory appears = CLI installed: the next health-check beat goes through bootstrap drift, and reconcile installs.
            try FileManager.default.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let claudePresentAfterInstall = await coordinator.cliPresent(named: "claude")
            #expect(claudePresentAfterInstall)
            let bootstrap = await coordinator.startupHealthCheck(consentedProviders: ["claude"])
            guard case .drift(let detail) = try #require(bootstrap.entries.first).status else {
                Issue.record("expected drift after config dir appeared")
                return
            }
            #expect(detail.missingEvents.count == HookConfigInstaller.claudeManagedEvents.count)
            try await coordinator.reconcileHealthReport(bootstrap)
            let keys = try hookKeys(ofConfigAt: claude.configPath)
            #expect(keys.count == HookConfigInstaller.claudeManagedEvents.count)
        case .uninstalledWithStaleManifest:
            // Directory is gone: no reinstall, the manifest stays empty.
            #expect(HookManifestJournal.load(url: manifestURL)?.entries.isEmpty ?? true)
        }
    }

    /// A single provider's install failure (config write error) does not affect the other provider: reconcile does not throw,
    /// the successful one still writes config and manifest as usual, and the failed one writes no entry and is left for a retry on the next tick.
    @Test
    func reconcileIsolatesPerProviderInstallFailure() async throws {
        // Use "the parent path is a regular file" to produce a deterministic write failure (the directory exists, passing the CLI-not-installed check).
        let blockedPath = dir.appendingPathComponent("blocked-parent").path
        try Data("file-not-dir".utf8).write(to: URL(fileURLWithPath: blockedPath))
        let blockedClaude = HookInstaller.ProviderSpec(
            provider: "claude",
            configPath: blockedPath + "/settings.json",
            socketPath: "/tmp/test-claude-code.sock",
            managedEvents: HookConfigInstaller.claudeManagedEvents,
            format: .grouped
        )
        let codex = codexSpec()
        let coordinator = makeCoordinator(providers: [blockedClaude, codex])

        let report = await coordinator.startupHealthCheck(consentedProviders: ["claude", "codex"])
        #expect(report.entries.count == 2)
        try await coordinator.reconcileHealthReport(report)

        #expect(FileManager.default.fileExists(atPath: codex.configPath))
        let saved = try #require(HookManifestJournal.load(url: manifestURL))
        #expect(saved.entries.map(\.provider) == ["codex"])
    }

    // MARK: - backups and originals (design/mechanisms.md "Hook installation")

    /// An agent's configuration is backed up before SlashVibe changes it. Each file holds, in its backup, what it was right before
    /// the latest change: before install the user's own file, before uninstall the installed one. Its original stays the user's
    /// own file through disconnect, reconnect and repair.
    @Test
    func everyChangeBacksUpEachFileAsItWasAndTheOriginalStaysTheUsers() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let userHooks = Data("{\"hooks\":{}}".utf8)
        let userToml = Data("model = \"o3\"\n".utf8)
        try userHooks.write(to: URL(fileURLWithPath: codex.configPath))
        try userToml.write(to: URL(fileURLWithPath: flagPath))
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })

        _ = try await coordinator.installProvider(named: "codex")
        #expect(FileManager.default.contents(atPath: codex.configPath + ".slashvibe-backup") == userHooks)
        #expect(FileManager.default.contents(atPath: flagPath + ".slashvibe-backup") == userToml)

        let installedHooks = try Data(contentsOf: URL(fileURLWithPath: codex.configPath))
        let installedToml = try Data(contentsOf: URL(fileURLWithPath: flagPath))
        #expect(installedToml != userToml)
        try await coordinator.uninstallProvider(named: "codex")
        #expect(FileManager.default.contents(atPath: codex.configPath + ".slashvibe-backup") == installedHooks)
        #expect(FileManager.default.contents(atPath: flagPath + ".slashvibe-backup") == installedToml)

        // Reconnected, then another tool replaces the hooks file and the next check repairs it.
        _ = try await coordinator.installProvider(named: "codex")
        try Data("{\"theme\":\"dark\"}".utf8).write(to: URL(fileURLWithPath: codex.configPath))
        try await coordinator.reconcileHealthReport(await coordinator.startupHealthCheck(consentedProviders: ["codex"]))
        #expect(try hookKeys(ofConfigAt: codex.configPath).count == HookConfigInstaller.codexManagedEvents.count)
        #expect(FileManager.default.contents(atPath: codex.configPath + ".slashvibe-original") == userHooks)
        #expect(FileManager.default.contents(atPath: flagPath + ".slashvibe-original") == userToml)
    }

    enum FirstChangeAfterUpgrade: CaseIterable {
        case launchCheck, disconnect
    }

    /// Connected by a version that kept only the rolling backup: while that backup still holds the user's own file, it becomes
    /// the original before it is overwritten. `config.toml` carries no marker, so none is claimed for it.
    @Test(.bug(id: "private-hook-original-after-upgrade", "Migrating a backup could make it readable by other accounts"),
          arguments: FirstChangeAfterUpgrade.allCases, [0o600, 0o644])
    func anEarlierConnectionKeepsTheOriginalItsBackupStillHolds(
        _ first: FirstChangeAfterUpgrade, liveMode: Int
    ) async throws {
        let manager = FileManager.default
        defer {
            do { try manager.removeItem(at: dir) }
            catch { Issue.record(error) }
        }
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath)
        let userHooks = Data("{\"theme\":\"dark\"}".utf8)
        try installConfigToDisk(codex)
        // The user may have made the current configuration shareable since the original was saved.
        let backup = codex.configPath + ".slashvibe-backup"
        let original = codex.configPath + ".slashvibe-original"
        try userHooks.write(to: URL(fileURLWithPath: backup))
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup)
        try manager.setAttributes([.posixPermissions: liveMode], ofItemAtPath: codex.configPath)
        try #require(!manager.fileExists(atPath: original))
        try Data("[features]\nhooks = true\n".utf8).write(to: URL(fileURLWithPath: flagPath))
        try HookManifestJournal.save(
            .init(version: 1, slashvibeVersion: "test", installedAt: Date(), entries: [try manifestEntry(for: codex)]),
            url: manifestURL
        )
        let coordinator = makeCoordinator(providers: [codex])

        switch first {
        case .launchCheck:
            try await coordinator.reconcileHealthReport(await coordinator.startupHealthCheck(consentedProviders: ["codex"]))
        case .disconnect:
            try await coordinator.uninstallProvider(named: "codex")
        }

        try #require(manager.contents(atPath: original) == userHooks)
        #expect(try manager.attributesOfItem(atPath: original)[.posixPermissions] as? Int == 0o600)
        #expect(!manager.fileExists(atPath: flagPath + ".slashvibe-original"))
    }

    /// The earlier version's backup already holds SlashVibe's hooks, so the user's own file is gone and no original is claimed.
    /// The connection after a disconnect keeps the file as it is then.
    @Test
    func anEarlierConnectionWithoutTheUsersFileClaimsNoOriginalUntilReconnected() async throws {
        let codex = codexSpec()
        let originalPath = codex.configPath + ".slashvibe-original"
        try installConfigToDisk(codex)
        let installed = try Data(contentsOf: URL(fileURLWithPath: codex.configPath))
        try installed.write(to: URL(fileURLWithPath: codex.configPath + ".slashvibe-backup"))
        let coordinator = makeCoordinator(providers: [codex])

        _ = try await coordinator.installProvider(named: "codex")
        try await coordinator.uninstallProvider(named: "codex")
        #expect(!FileManager.default.fileExists(atPath: originalPath))

        let ownHooks = Data("{\"theme\":\"dark\"}".utf8)
        try ownHooks.write(to: URL(fileURLWithPath: codex.configPath))
        _ = try await coordinator.installProvider(named: "codex")
        #expect(FileManager.default.contents(atPath: originalPath) == ownHooks)
    }

    /// No configuration file is changed without its original: when the one of `config.toml` cannot be written, the connection
    /// fails and neither file changes.
    @Test(.bug(id: "private-hook-original-after-upgrade", "A link to the rolling backup cannot keep the original"),
          arguments: [false, true])
    func aFileIsNotChangedWhenItsOriginalCannotBeWritten(linkToBackup: Bool) async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath)
        let userHooks = Data("{\"theme\":\"dark\"}".utf8)
        let userToml = Data("model = \"o3\"\n".utf8)
        try userHooks.write(to: URL(fileURLWithPath: codex.configPath))
        try userToml.write(to: URL(fileURLWithPath: flagPath))
        let original = flagPath + ".slashvibe-original"
        let backup = flagPath + ".slashvibe-backup"
        let earlier = Data("model = \"earlier\"\n".utf8)
        if linkToBackup {
            try earlier.write(to: URL(fileURLWithPath: backup))
            try FileManager.default.createSymbolicLink(atPath: original, withDestinationPath: backup)
        } else {
            try FileManager.default.createDirectory(atPath: original, withIntermediateDirectories: true)
        }

        await #expect {
            try await makeCoordinator(providers: [codex]).installProvider(named: "codex")
        } throws: { error in
            guard case HookInstaller.InstallError.backupFailed(flagPath, _) = error else { return false }
            return true
        }

        #expect(try Data(contentsOf: URL(fileURLWithPath: codex.configPath)) == userHooks)
        #expect(try Data(contentsOf: URL(fileURLWithPath: flagPath)) == userToml)
        if linkToBackup {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: original) == backup)
            #expect(FileManager.default.contents(atPath: backup) == earlier)
        }
    }

    /// The earlier version's backup may be the only copy of the user's file: one that cannot be read is not overwritten, and
    /// the failure is not reported as an unreadable configuration, which the automatic shutoff would complete on.
    @Test
    func anEarlierBackupThatCannotBeReadIsNotOverwritten() async throws {
        let codex = codexSpec()
        let backupPath = codex.configPath + ".slashvibe-backup"
        let userHooks = Data("{\"theme\":\"dark\"}".utf8)
        try installConfigToDisk(codex)
        let installed = try Data(contentsOf: URL(fileURLWithPath: codex.configPath))
        try userHooks.write(to: URL(fileURLWithPath: backupPath))
        #expect(chmod(backupPath, 0) == 0)
        defer { chmod(backupPath, 0o644) }

        await #expect {
            try await makeCoordinator(providers: [codex]).uninstallProvider(named: "codex")
        } throws: { error in
            guard case HookInstaller.InstallError.backupFailed(codex.configPath, _) = error else { return false }
            return true
        }

        #expect(chmod(backupPath, 0o644) == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: backupPath)) == userHooks)
        #expect(try Data(contentsOf: URL(fileURLWithPath: codex.configPath)) == installed)
    }

    /// Dotfiles managers link an agent's configuration to a file of their own: install and uninstall change that file and leave the
    /// link, and Codex trust stays keyed by the path Codex reads.
    @Test
    func aLinkedConfigurationStaysALinkAndItsTargetIsChanged() async throws {
        let dotfiles = dir.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let realHooks = dotfiles.appendingPathComponent("hooks.json")
        let realToml = dotfiles.appendingPathComponent("config.toml")
        try Data("{\"theme\":\"dark\"}".utf8).write(to: realHooks)
        try Data("model = \"o3\"\n".utf8).write(to: realToml)
        try FileManager.default.createSymbolicLink(atPath: codex.configPath, withDestinationPath: realHooks.path)
        try FileManager.default.createSymbolicLink(atPath: flagPath, withDestinationPath: realToml.path)
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })

        try await coordinator.installProvider(named: "codex")
        #expect(try String(contentsOf: realHooks, encoding: .utf8).contains("slashvibe"))
        #expect(try String(contentsOf: realToml, encoding: .utf8).contains("[hooks.state.\"\(codex.configPath):"))

        try await coordinator.uninstallProvider(named: "codex")
        #expect(try !String(contentsOf: realHooks, encoding: .utf8).contains("slashvibe"))
        #expect(try !String(contentsOf: realToml, encoding: .utf8).contains("[hooks.state."))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: codex.configPath) == realHooks.path)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: flagPath) == realToml.path)
    }

    /// A linked configuration that held nothing but SlashVibe's hooks: turning the agent off and on again keeps the link.
    @Test
    func aLinkSurvivesTurningTheAgentOffAndOnAgain() async throws {
        let dotfiles = dir.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let codex = codexSpec(featureFlagPath: dir.appendingPathComponent("codex-config.toml").path)
        let realHooks = dotfiles.appendingPathComponent("hooks.json")
        try Data("{}".utf8).write(to: realHooks)
        try FileManager.default.createSymbolicLink(
            atPath: codex.configPath, withDestinationPath: "dotfiles/hooks.json")
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })

        try await coordinator.installProvider(named: "codex")
        try await coordinator.uninstallProvider(named: "codex")
        try await coordinator.installProvider(named: "codex")

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: codex.configPath) == "dotfiles/hooks.json")
        #expect(try String(contentsOf: realHooks, encoding: .utf8).contains("slashvibe"))
    }

    /// The whole configuration directory is linked, and the file in it is a relative link: `..` starts at the real directory.
    @Test
    func aRelativeLinkInsideALinkedDirectoryLeadsToTheFileTheAgentReads() async throws {
        let real = dir.appendingPathComponent("dots/codex", isDirectory: true)
        let shared = dir.appendingPathComponent("dots/shared", isDirectory: true)
        let bystander = dir.appendingPathComponent("shared", isDirectory: true)
        for directory in [real, shared, bystander] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: directory.appendingPathComponent("hooks.json"))
        }
        let config = real.appendingPathComponent("linked.json")
        try FileManager.default.createSymbolicLink(atPath: config.path, withDestinationPath: "../shared/hooks.json")
        let linkedDirectory = dir.appendingPathComponent("codex-home")
        try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: real)
        let codex = codexSpec(
            configPath: linkedDirectory.appendingPathComponent("linked.json").path,
            featureFlagPath: dir.appendingPathComponent("codex-config.toml").path)

        try await makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })
            .installProvider(named: "codex")

        #expect(try String(contentsOf: config, encoding: .utf8).contains("slashvibe"))
        #expect(try Data(contentsOf: bystander.appendingPathComponent("hooks.json")) == Data("{}".utf8))
    }

    /// Codex's config.toml cannot be changed: the install fails before it puts a hook in hooks.json.
    @Test
    func noHookIsLeftBehindWhenTheCodexFeatureFlagCannotBeWritten() async throws {
        let store = dir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let stored = store.appendingPathComponent("config.toml")
        try Data("model = \"o3\"\n".utf8).write(to: stored)
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        try FileManager.default.createSymbolicLink(atPath: flagPath, withDestinationPath: stored.path)
        let codex = codexSpec(featureFlagPath: flagPath)
        #expect(chmod(store.path, 0o555) == 0)
        defer { chmod(store.path, 0o755) }

        await #expect(throws: HookInstaller.InstallError.self) {
            try await makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })
                .installProvider(named: "codex")
        }
        #expect(!FileManager.default.fileExists(atPath: codex.configPath))
    }

    /// A link into a read-only store, as Nix makes them: the install names the file it cannot change.
    @Test
    func aConfigurationThatCannotBeWrittenIsNamed() async throws {
        let store = dir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let codex = codexSpec(featureFlagPath: dir.appendingPathComponent("codex-config.toml").path)
        let stored = store.appendingPathComponent("hooks.json")
        try Data("{}".utf8).write(to: stored)
        try FileManager.default.createSymbolicLink(atPath: codex.configPath, withDestinationPath: stored.path)
        #expect(chmod(store.path, 0o555) == 0)
        defer { chmod(store.path, 0o755) }

        await #expect {
            try await makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })
                .installProvider(named: "codex")
        } throws: { error in
            guard case HookInstaller.InstallError.configUnwritable(codex.configPath, _) = error else { return false }
            return true
        }
        #expect(try Data(contentsOf: stored) == Data("{}".utf8))
    }

    /// A config.toml with CRLF line ends keeps them, and a second install finds the trust entries of the first.
    @Test
    func codexConfigWithCRLFLineEndsIsNotRespacedOrGivenASecondTrustTable() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        try Data("model = \"o3\"\r\nnotes = \"x\"\r\n".utf8).write(to: URL(fileURLWithPath: flagPath))
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })

        try await coordinator.installProvider(named: "codex")
        let first = try String(contentsOfFile: flagPath, encoding: .utf8)
        #expect(first.hasPrefix("model = \"o3\"\r\nnotes = \"x\"\r\n"))

        // An editor saves the whole file with CRLF line ends.
        let saved = first.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        try Data(saved.utf8).write(to: URL(fileURLWithPath: flagPath))
        try await coordinator.installProvider(named: "codex")

        #expect(try String(contentsOfFile: flagPath, encoding: .utf8) == saved)
    }

    /// A configuration only its owner can read has copies only its owner can read, also over a backup that was open to others.
    @Test
    func aPrivateConfigurationHasAPrivateBackup() async throws {
        let claude = claudeSpec()
        let backupPath = claude.configPath + ".slashvibe-backup"
        let original = Data("{\"env\":{\"KEY\":\"secret\"}}".utf8)
        try original.write(to: URL(fileURLWithPath: claude.configPath))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: backupPath))
        #expect(chmod(claude.configPath, 0o600) == 0)
        #expect(chmod(backupPath, 0o644) == 0)

        try await makeCoordinator(providers: [claude]).installProvider(named: "claude")

        for path in [backupPath, claude.configPath + ".slashvibe-original"] {
            #expect(FileManager.default.contents(atPath: path) == original)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        }
        #expect(try FileManager.default.attributesOfItem(atPath: claude.configPath)[.posixPermissions] as? Int == 0o600)
    }

    @Test(.bug(id: "private-hook-original-after-upgrade", "Copies must keep the file's access rules even in a shared directory"),
          arguments: [false, true])
    func copiesKeepTheConfigurationsOwnAccessRules(inherited: Bool) async throws {
        let claude = claudeSpec()
        let manager = FileManager.default
        defer {
            do { try manager.removeItem(at: dir) }
            catch { Issue.record(error) }
        }
        if inherited { try setAccessRule("deny,file_inherit,only_inherit:execute", at: dir.path) }
        try Data("{\"theme\":\"dark\"}".utf8).write(to: URL(fileURLWithPath: claude.configPath))
        try manager.setAttributes([.posixPermissions: 0o640], ofItemAtPath: claude.configPath)
        if !inherited { try setAccessRule("deny:execute", at: claude.configPath) }
        let expected = try accessRules(at: claude.configPath)
        // New files in the directory would normally inherit an extra grant.
        try setAccessRule("allow,file_inherit,directory_inherit:read", at: dir.path)

        try await makeCoordinator(providers: [claude]).installProvider(named: "claude")

        for suffix in [".slashvibe-backup", ".slashvibe-original"] {
            let path = claude.configPath + suffix
            #expect(try manager.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o640)
            #expect(try accessRules(at: path) == expected)
        }
    }

    private func setAccessRule(_ rule: String, at path: String) throws {
        let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:\(rule)\n"
        let acl = try #require(acl_from_text(text))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        try #require(acl_set_file(path, ACL_TYPE_EXTENDED, acl) == 0)
    }

    private func accessRules(at path: String) throws -> String {
        let acl = try #require(acl_get_file(path, ACL_TYPE_EXTENDED))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let text = try #require(acl_to_text(acl, nil))
        defer { acl_free(text) }
        return String(cString: text)
    }

    /// No configuration file is changed without its backup: when the backup cannot be written, install and uninstall both fail
    /// and leave the file as it was.
    @Test
    func aFileIsNotChangedWhenItsBackupCannotBeWritten() async throws {
        let claude = claudeSpec()
        let original = Data("{\"theme\":\"dark\"}".utf8)
        try original.write(to: URL(fileURLWithPath: claude.configPath))
        let backupPath = claude.configPath + ".slashvibe-backup"
        try FileManager.default.createDirectory(atPath: backupPath, withIntermediateDirectories: true)
        let coordinator = makeCoordinator(providers: [claude])

        await #expect(throws: (any Error).self) { try await coordinator.installProvider(named: "claude") }
        #expect(try Data(contentsOf: URL(fileURLWithPath: claude.configPath)) == original)

        try FileManager.default.removeItem(atPath: backupPath)
        try await coordinator.installProvider(named: "claude")
        let installed = try Data(contentsOf: URL(fileURLWithPath: claude.configPath))
        try FileManager.default.removeItem(atPath: backupPath)
        try FileManager.default.createDirectory(atPath: backupPath, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await coordinator.uninstallProvider(named: "claude") }
        #expect(try Data(contentsOf: URL(fileURLWithPath: claude.configPath)) == installed)
    }

    /// The startup check connects every agent in the consent set; an agent whose backup cannot be written is left as it
    /// was and the others are connected (design/mechanisms.md "Hook installation").
    @Test
    func anAgentWhoseBackupCannotBeWrittenIsSkippedAndTheOthersConnect() async throws {
        let claude = claudeSpec()
        let codex = codexSpec()
        let original = Data("{\"theme\":\"dark\"}".utf8)
        try original.write(to: URL(fileURLWithPath: claude.configPath))
        try FileManager.default.createDirectory(atPath: claude.configPath + ".slashvibe-backup", withIntermediateDirectories: true)
        let coordinator = makeCoordinator(providers: [claude, codex])

        let report = await coordinator.startupHealthCheck(consentedProviders: ["claude", "codex"])
        try await coordinator.reconcileHealthReport(report)

        #expect(try Data(contentsOf: URL(fileURLWithPath: claude.configPath)) == original)
        let codexConfig = try String(contentsOf: URL(fileURLWithPath: codex.configPath), encoding: .utf8)
        #expect(codexConfig.contains("slashvibe"))
        let saved = try #require(HookManifestJournal.load(url: manifestURL))
        #expect(saved.entries.map(\.provider) == ["codex"])
    }

    // MARK: - unreadable configuration (design/mechanisms.md "Hook installation")

    /// A settings.json that exists but cannot be read is not the same as none: the connection fails with
    /// `configUnreadable` naming the file, and the file keeps every byte, with no backup and no manifest entry written.
    @Test
    func unreadableClaudeSettingsIsNotReplaced() async throws {
        let claude = claudeSpec()
        let original = Data("{\"theme\":\"dark\",\"model\":\"opus\"}".utf8)
        try original.write(to: URL(fileURLWithPath: claude.configPath))
        #expect(chmod(claude.configPath, 0) == 0)
        defer { chmod(claude.configPath, 0o644) }
        let coordinator = makeCoordinator(providers: [claude])

        let report = await coordinator.startupHealthCheck(consentedProviders: ["claude"])
        let result = try await coordinator.reconcileHealthReport(report)
        guard case .failed(let error) = try #require(result["claude"]),
              case HookInstaller.InstallError.configUnreadable(let path, _) = error
        else {
            Issue.record("expected configUnreadable, got \(String(describing: result["claude"]))")
            return
        }
        #expect(path == claude.configPath)
        // The text goes to the system log: the file's name and the error codes, not the directory with the user's account name.
        let file = (claude.configPath as NSString).lastPathComponent
        #expect("\(error)" == "configUnreadable file=\(file) reason=NSCocoaErrorDomain 257, NSPOSIXErrorDomain 13")
        await #expect(throws: (any Error).self) { try await coordinator.installProvider(named: "claude") }

        #expect(chmod(claude.configPath, 0o644) == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: claude.configPath)) == original)
        #expect(!FileManager.default.fileExists(atPath: claude.configPath + ".slashvibe-backup"))
        #expect(HookManifestJournal.load(url: manifestURL)?.entries.isEmpty ?? true)
    }

    /// A Codex config.toml that is not UTF-8 text cannot be edited line by line: install fails and neither file is touched.
    @Test
    func codexConfigThatIsNotTextIsNotReplaced() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let original = Data([0xFF, 0xFE, 0x00, 0x68, 0x6F])
        try original.write(to: URL(fileURLWithPath: flagPath))
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })

        await #expect(throws: HookInstaller.InstallError.unsupportedConfiguration) {
            try await coordinator.installProvider(named: "codex")
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: flagPath)) == original)
        #expect(!FileManager.default.fileExists(atPath: codex.configPath))
        #expect(!FileManager.default.fileExists(atPath: flagPath + ".slashvibe-backup"))
    }

    /// Turning Codex off with a config.toml that stopped being UTF-8 text fails and keeps both files: the config is not
    /// emptied, and the hooks stay in place for the switch that stays on.
    @Test
    func turningCodexOffWithAConfigThatIsNotTextFailsAndKeepsBothFiles() async throws {
        let flagPath = dir.appendingPathComponent("codex-config.toml").path
        let codex = codexSpec(featureFlagPath: flagPath, managesHookTrust: true)
        let coordinator = makeCoordinator(providers: [codex], codexVersionProbe: { "codex-cli 0.149.1" })
        try await coordinator.installProvider(named: "codex")
        let reencoded = try Data(contentsOf: URL(fileURLWithPath: flagPath)) + Data([0x23, 0xC4, 0xE3, 0x0A])
        try reencoded.write(to: URL(fileURLWithPath: flagPath))
        let hooks = try Data(contentsOf: URL(fileURLWithPath: codex.configPath))

        await #expect(throws: HookInstaller.InstallError.unsupportedConfiguration) {
            try await coordinator.uninstallProvider(named: "codex")
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: flagPath)) == reencoded)
        #expect(try Data(contentsOf: URL(fileURLWithPath: codex.configPath)) == hooks)
    }
}

/// Version gate stub: simulates a codex upgrade midway through a test. Reads and writes are serialized by the test flow, with no concurrency races.
private final class VersionProbeStub: @unchecked Sendable {
    var output: String?
}

private final class DeniedHookRemoval: FileManager, @unchecked Sendable {
    override func removeItem(atPath path: String) throws {
        if path.hasSuffix("claude-settings.json") { throw CocoaError(.fileWriteNoPermission) }
        try super.removeItem(atPath: path)
    }
}
