import AppKit
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SwiftUI

/// The icon the device dashboard draws for an agent's cards, chosen by the provider code the device receives. The images are the
/// firmware's own pixels, exported by `Scripts/firmware-screen/export_agent_icons.py` into `Assets.xcassets/AgentIcons`. The
/// white glyphs the firmware draws for its dark screen are template images and take the foreground color; the others keep their
/// colors. Decorative: the row title next to it already names the agent.
struct AgentIcon: View {
    let product: AgentProduct

    var body: some View {
        if let asset = Self.assetName(for: product) {
            Image(Self.bundled(asset))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: Theme.Layout.settingsRowIconSize, height: Theme.Layout.settingsRowIconSize)
                .accessibilityHidden(true)
        }
    }

    /// The surface picks only between the two Codex codes, which the firmware draws with one icon.
    static func assetName(for product: AgentProduct) -> String? {
        assetName(for: AgentMonitorDisplayProjection.providerCode(for: product, surface: .unknown))
    }

    static func assetName(for code: ScreenTaskProviderCode) -> String? {
        switch code {
        case .unknown: nil
        case .claudeCode: "AgentIconClaudeCode"
        case .codexCLI, .codexApp: "AgentIconCodex"
        case .geminiCLI: "AgentIconGeminiCLI"
        case .grokBot: "AgentIconGrokBot"
        case .openCode: "AgentIconOpenCode"
        }
    }

    /// A mapped asset that is not in the bundle is a broken build: the export was not run or its output was not added.
    private static func bundled(_ asset: String) -> String {
        guard NSImage(named: NSImage.Name(asset)) != nil else {
            preconditionFailure("Missing agent icon asset \(asset); run Scripts/firmware-screen/export_agent_icons.py")
        }
        return asset
    }
}
