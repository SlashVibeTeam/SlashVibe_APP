import AppKit
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import Testing
@testable import SlashVibeApp

/// The agent lists the user sees are explicit mappings over `AgentProduct` (design/data-plane.md "Where an agent is registered").
@Suite struct AgentConnectionTests {

    @Test
    func settingsRowsFollowTheAgentChapters() {
        // Claude Code, Codex and OpenCode connect through hooks, and Grok Bot is read-only.
        #expect(AgentProduct.allCases.map(\.connection)
            == [.hooks(.claudeCode), .hooks(.codex), .hooks(.openCode), .readOnly])
    }

    @Test @MainActor
    func agentRowShowsTheIconTheDeviceDrawsForThatAgentsCards() throws {
        // The firmware's provider code -> icon table, as the export read it from the pinned SlashVibe_Screen revision.
        let provenance = URL(fileURLWithPath: #filePath)
            // Tests/SlashVibeTests/Settings/<this file>: four levels up is the repository root
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Scripts/firmware-screen/agent_icons_provenance.json")
        let exported = try JSONDecoder().decode(ExportedAgentIcons.self, from: Data(contentsOf: provenance))
        var firmwareAsset: [ScreenTaskProviderCode: String] = [:]
        for (asset, icon) in exported.icons {
            for raw in icon.providerCodes { firmwareAsset[try #require(ScreenTaskProviderCode(rawValue: raw))] = asset }
        }

        let codes = (UInt8.min...UInt8.max).compactMap(ScreenTaskProviderCode.init(rawValue:)).filter { $0 != .unknown }
        for code in codes {
            let asset = AgentIcon.assetName(for: code)
            #expect(asset == firmwareAsset[code], "\(code)")
            #expect(asset.flatMap { NSImage(named: NSImage.Name($0)) } != nil, "\(code) is not in the App bundle")
        }
        // The row has no session surface; it may ignore it only while every surface gets the same icon on the device.
        for product in AgentProduct.allCases {
            for surface in [SessionSurface.cli, .daemonCLI, .gui, .unknown] {
                let deviceCode = AgentTaskBoardProjection.providerCode(for: product, surface: surface)
                #expect(AgentIcon.assetName(for: product) == firmwareAsset[deviceCode], "\(product) \(surface)")
            }
        }
    }

    @Test @MainActor
    func onboardingAgentPageShowsSharpIconsRatherThanEnlargedDevicePixels() throws {
        // The page's largest icon is 114 pt, which a 2x display draws with 228 px.
        for product in AgentProduct.allCases {
            let asset = try #require(AgentIcon.assetName(for: product, size: 114), "\(product)")
            let image = try #require(NSImage(named: NSImage.Name(asset)), "\(asset) is not in the App bundle")
            // A vector representation has no pixel size of its own.
            #expect(image.representations.contains { $0.pixelsWide == NSImageRepMatchesDevice || $0.pixelsWide >= 228 },
                    "\(asset)")
        }
    }
}

/// `Scripts/firmware-screen/agent_icons_provenance.json`, written by `export_agent_icons.py`.
private struct ExportedAgentIcons: Decodable {
    struct Icon: Decodable {
        let providerCodes: [UInt8]

        enum CodingKeys: String, CodingKey { case providerCodes = "provider_codes" }
    }

    let icons: [String: Icon]
}
