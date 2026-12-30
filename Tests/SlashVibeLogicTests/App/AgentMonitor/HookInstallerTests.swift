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
        featureFlagPath: String? = nil,
        managesHookTrust: Bool = false
    ) -> HookInstaller.ProviderSpec {
        .init(
            provider: "codex",
            configPath: dir.appendingPathComponent("codex-hooks.json").path,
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

    /// Lines standing where one of our hashes stood. The bracketed ones have taken in a table the user wrote.
    private static let unrewritableTrustLines = [
        "note = \"unfinished\n",
        "not toml\n",
        "\"a\\qb\" = 1\n",
        "trusted_hash = [\n[projects.x]\ntrust_level = \"trusted\"\n]\n",
        "trusted_hash = \"a\" [\n[projects.x]\ntrust_level = \"trusted\"\n] \"b\"\n",
        "trusted_hash = \"\"\"a\"\"\" [\n[projects.x]\ntrust_level = \"trusted\"\n]\n",
        "enabled = {\n[projects.x]\ntrust_level = \"trusted\"\n}\n",
        "trusted_content_hash = [\"a\"]\n",
    ]

    @Test(.bug(id: "codex-trust-key-spelling", "Rewriting an unreadable or unclosed trust table lost the user's lines"),
          arguments: HookInstallerTests.unrewritableTrustLines)
    func connectAndDisconnectAreRefusedWhileOurTrustTableCannotBeRewritten(_ lines: String) async throws {
        let (installer, hooks, flag) = try await connectCodex()
        var config = try String(contentsOf: flag, encoding: .utf8)
        let hash = try #require(config.range(of: "trusted_hash = \"sha256:[0-9a-f]+\"\n", options: .regularExpression))
        config.replaceSubrange(hash, with: lines)
        try Data(config.utf8).write(to: flag)
        let files = [hooks, flag, manifestURL]
        let previous = try files.map { try Data(contentsOf: $0) }

        await #expect(throws: HookInstaller.InstallError.unsupportedConfiguration) {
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

        await #expect(throws: HookInstaller.InstallError.unsupportedConfiguration) {
            try await installer.installProvider(named: "codex")
        }
        #expect(try files.map { try Data(contentsOf: $0) } == previous)

        try await installer.uninstallProvider(named: "codex")
        try await installer.installProvider(named: "codex")
        #expect(try #require(HookManifestJournal.load(url: manifestURL)).entries.map(\.provider) == ["codex"])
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
        let (installer, hooks, flag) = try await connectCodex()
        var turnedOff = try String(contentsOf: flag, encoding: .utf8)
        let header = try #require(turnedOff.range(of: "[hooks.state.\"\(hooks.path):permission_request:0:0\"]\n"))
        turnedOff.insert(contentsOf: "enabled = false\n", at: header.upperBound)
        try Data(turnedOff.utf8).write(to: flag)
        var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: hooks)) as? [String: Any])
        var events = try #require(root["hooks"] as? [String: Any])
        let ours = try #require(events["PermissionRequest"] as? [Any])
        events["PermissionRequest"] = ours + [["hooks": [["type": "command", "command": "other-tool"]]]]
        root["hooks"] = events
        try JSONSerialization.data(withJSONObject: root).write(to: hooks)
        let originalHooks = try Data(contentsOf: hooks)

        await #expect(throws: HookInstaller.InstallError.unsupportedConfiguration) {
            try await installer.installProvider(named: "codex")
        }
        _ = await installer.maintainHooks(consentedProviders: ["codex"], startup: true, during: .init())

        #expect(try Data(contentsOf: hooks) == originalHooks)
        #expect(try Data(contentsOf: flag) == Data(turnedOff.utf8))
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
                      "[features]\n\"hooks\" = false\n", "features = { hooks = true }\n", "[[features]]\n",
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
        #expect(healthy == [])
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
