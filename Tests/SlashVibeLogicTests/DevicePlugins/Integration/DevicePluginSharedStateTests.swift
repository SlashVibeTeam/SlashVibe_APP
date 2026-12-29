import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

/// Every SlashVibe build run by the same macOS user shares one `~/.slashvibe`: two asset coordinators over the real stores in one temporary
/// root stand for two running builds, and what is asserted is the files they leave behind (plugin-package-v1 "Enablement State",
/// plugin-link-v1 "Config injection and effect").
@Suite
struct DevicePluginSharedStateTests {
    private struct Root {
        let url: URL
        var stateFile: URL { url.appendingPathComponent("plugin-state.json", isDirectory: false) }
        var configDirectory: URL { url.appendingPathComponent("plugin-configs", isDirectory: true) }
    }

    private func makeRoot() throws -> Root {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sv-plugin-shared-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return Root(url: url)
    }

    /// One running build, started over the shared root with the same two plugins installed.
    private func startBuild(_ root: Root) async throws -> DevicePluginAssetCoordinator {
        let fields = [
            try DevicePluginConfigField(key: "token", title: "Token", kind: .secret),
            try DevicePluginConfigField(key: "mode", title: "Mode", kind: .choice(["quiet", "loud"])),
        ]
        let manifests = StubDevicePluginManifestSource()
        await manifests.setOutcomes(try ["a.alpha", "b.beta"].map { id in
            .loaded(DiscoveredDevicePlugin(
                manifest: try DevicePluginManifest(id: id, displayName: id, entry: "run.sh", config: fields, version: "1.0.0"),
                directory: root.url.appendingPathComponent("plugins/\(id)", isDirectory: true)))
        })
        let assets = DevicePluginAssetCoordinator(
            manifestSource: manifests,
            installer: StubDevicePluginInstaller(),
            configStore: DevicePluginConfigStore(configDirectory: root.configDirectory),
            enablementStore: DevicePluginEnablementStore(fileURL: root.stateFile))
        await assets.start()
        return assets
    }

    enum Action: Sendable {
        case enable(String)
        case disable(String)
        case uninstall(String)
    }

    struct Step: Sendable {
        let build: Int
        let action: Action
    }

    /// The steps in order, and the disabled plugins a build started afterwards finds.
    static let enablementRows: [([Step], Set<String>)] = [
        ([Step(build: 0, action: .disable("a.alpha")), Step(build: 1, action: .disable("b.beta"))],
         ["a.alpha", "b.beta"]),
        ([Step(build: 0, action: .disable("a.alpha")), Step(build: 1, action: .disable("b.beta")),
          Step(build: 0, action: .enable("a.alpha"))],
         ["b.beta"]),
        // The record being removed was written by the other build, too.
        ([Step(build: 1, action: .disable("a.alpha")), Step(build: 1, action: .disable("b.beta")),
          Step(build: 0, action: .uninstall("a.alpha"))],
         ["b.beta"]),
    ]

    @Test(
        .bug(id: "shared-plugin-state-overwritten", "A toggle in one build dropped the plugins another build had disabled"),
        arguments: enablementRows)
    func pluginsDisabledInOneBuildStayDisabledWhenAnotherBuildTogglesOrUninstalls(
        steps: [Step],
        expected: Set<String>
    ) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root.url) }
        let builds = [try await startBuild(root), try await startBuild(root)]

        for step in steps {
            let assets = builds[step.build]
            switch step.action {
            case .enable(let id): try await assets.setEnabled(id, true)
            case .disable(let id): try await assets.setEnabled(id, false)
            case .uninstall(let id): try await assets.uninstall(pluginID: id)
            }
        }

        #expect(try await DevicePluginEnablementStore(fileURL: root.stateFile).loadDisabledPluginIDs() == expected)
    }

    @Test(.bug(id: "shared-plugin-config-overwritten", "A field edit in one build reset the fields another build had saved"))
    func secretSavedInOneBuildSurvivesAnotherBuildsFieldEdit() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root.url) }
        let first = try await startBuild(root)
        let second = try await startBuild(root)

        try await first.setConfigValue(pluginID: "a.alpha", key: "token", value: .string("example-token"))
        try await second.setConfigValue(pluginID: "a.alpha", key: "mode", value: .string("loud"))

        let onDisk = try await DevicePluginConfigStore(configDirectory: root.configDirectory).load(pluginID: "a.alpha")
        #expect(onDisk == ["token": .string("example-token"), "mode": .string("loud")])
    }
}
