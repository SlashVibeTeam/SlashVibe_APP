import Foundation
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

/// Grok Build's hook installation: one file of its own in `$GROK_HOME/hooks/` (design/agents/grok-build.md "Hook installation").
/// Everything happens in a temporary directory; the user's `~/.grok` is never touched.
@Suite struct GrokBuildHookInstallationTests {

    private struct Sandbox {
        let root: URL
        let grokHome: URL
        let hooks: URL
        let relay: URL
        let installer: HookInstaller

        init(createGrokHome: Bool = true) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("grok-install-\(UUID().uuidString)")
            grokHome = root.appendingPathComponent("grok-home")
            hooks = AgentMonitorPaths.grokBuildHooksDirectoryURL(environment: ["GROK_HOME": grokHome.path])
            if createGrokHome {
                try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
            }
            let bundledRelay = root.appendingPathComponent("bundle/hook-relay")
            try FileManager.default.createDirectory(at: bundledRelay.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("relay".utf8).write(to: bundledRelay)
            relay = root.appendingPathComponent("support/hook-relay")
            installer = HookInstaller(
                relayBundledURL: bundledRelay,
                relayDestinationURL: relay,
                manifestURL: root.appendingPathComponent("support/hook-manifest.json"),
                providers: [.init(
                    provider: "grokbuild",
                    configPath: hooks.path,
                    socketPath: root.appendingPathComponent("state/grok-build.sock").path,
                    managedEvents: [],
                    format: .pluginFiles,
                    pluginFiles: GrokBuildHookTemplate.files,
                    pluginMarker: GrokBuildHookTemplate.marker,
                    pluginDirectory: .shared
                )],
                slashvibeVersion: "test"
            )
        }

        var installed: URL { hooks.appendingPathComponent(GrokBuildHookTemplate.fileName) }
    }

    /// Grok Build 1.0.44 user guide `10-hooks.md`, "The Hook JSON Format": `{hooks: {Event: [{hooks: [{type, command, timeout}]}]}}`.
    /// The command runs the relay with `--source grokbuild`; a missing hooks directory is created.
    @Test
    func installWritesOneValidHookFileForEveryEventIntoTheGrokHome() async throws {
        let sandbox = try Sandbox()
        try await sandbox.installer.installProvider(named: "grokbuild")

        let data = try Data(contentsOf: sandbox.installed)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try #require(root["hooks"] as? [String: Any])
        #expect(Set(hooks.keys) == Set(GrokBuildHookTemplate.events))
        for event in GrokBuildHookTemplate.events {
            let groups = try #require(hooks[event] as? [[String: Any]])
            let handler = try #require((groups.first?["hooks"] as? [[String: Any]])?.first)
            let command = try #require(handler["command"] as? String)
            #expect(handler["type"] as? String == "command")
            #expect(handler["timeout"] as? Int == 5)
            #expect(command.hasPrefix("'\(sandbox.relay.path)' --source grokbuild --socket-path '"))
            #expect(command.contains("grok-build.sock"))
            #expect(!command.contains("--blocking"))
            #expect(command.hasSuffix("# \(GrokBuildHookTemplate.marker)"))
            #expect(groups.first?["matcher"] == nil)
        }
        let report = await sandbox.installer.startupHealthCheck(consentedProviders: ["grokbuild"])
        #expect(report.entries.map(\.status) == [.healthy])
    }

    /// The global hooks directory is shared with other tools: a file of the same name without the marker blocks the install, and
    /// uninstall removes only SlashVibe's file, leaving the directory and other files as they are.
    @Test
    func sharedHooksDirectoryKeepsOtherFilesAndAForeignSameNameFileBlocksInstall() async throws {
        let sandbox = try Sandbox()
        try FileManager.default.createDirectory(at: sandbox.hooks, withIntermediateDirectories: true)
        let other = sandbox.hooks.appendingPathComponent("other-tool.json")
        try Data(#"{"hooks":{}}"#.utf8).write(to: other)

        try await sandbox.installer.installProvider(named: "grokbuild")
        try await sandbox.installer.uninstallProvider(named: "grokbuild")
        #expect(!FileManager.default.fileExists(atPath: sandbox.installed.path))
        #expect(FileManager.default.fileExists(atPath: other.path))

        try Data(#"{"hooks":{}}"#.utf8).write(to: sandbox.installed)
        await #expect(throws: HookInstaller.InstallError.pluginFileConflict([GrokBuildHookTemplate.fileName])) {
            try await sandbox.installer.installProvider(named: "grokbuild")
        }
        try await sandbox.installer.uninstallProvider(named: "grokbuild")
        #expect(FileManager.default.fileExists(atPath: sandbox.installed.path))
    }

    /// No `$GROK_HOME` means Grok Build was never run: nothing is written and nothing fails, and the health patrol installs once the
    /// directory appears.
    @Test
    func missingGrokHomeDefersInstallWithoutCreatingIt() async throws {
        let sandbox = try Sandbox(createGrokHome: false)
        try await sandbox.installer.installProvider(named: "grokbuild")
        #expect(!FileManager.default.fileExists(atPath: sandbox.grokHome.path))
        #expect(await !sandbox.installer.cliPresent(named: "grokbuild"))
    }

    /// A non-empty `$GROK_HOME` is used as it is, else `~/.grok` (`resolve_grok_home_from` in Grok Build's `xai-dirs`).
    @Test
    func grokHomeFollowsTheOfficialOverrideRule() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(AgentMonitorPaths.grokBuildHomeURL(environment: [:]).path == home.appendingPathComponent(".grok").path)
        #expect(AgentMonitorPaths.grokBuildHomeURL(environment: ["GROK_HOME": ""]).path == home.appendingPathComponent(".grok").path)
        #expect(AgentMonitorPaths.grokBuildHomeURL(environment: ["GROK_HOME": "/opt/g"]).path == "/opt/g")
    }
}
