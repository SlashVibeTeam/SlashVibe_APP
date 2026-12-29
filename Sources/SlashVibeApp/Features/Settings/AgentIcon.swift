import AppKit
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SwiftUI

/// The icon the device dashboard draws for an agent's cards, chosen by the provider code the device receives. Up to the Settings
/// row size the images are the firmware's own pixels, exported by `Scripts/firmware-screen/export_agent_icons.py` into
/// `Assets.xcassets/AgentIcons`. Above it the same marks are vector art from `Assets.xcassets/AgentIconsLarge`, added by hand
/// (THIRD_PARTY_NOTICES.md, section "Agent icons"), a folder the export does not touch. The white glyphs the firmware draws for
/// its dark screen are template images and take the foreground color; the others keep their colors. Decorative: the name next
/// to it already names the agent.
struct AgentIcon: View {
    let product: AgentProduct
    var size: CGFloat = Theme.Layout.settingsRowIconSize

    var body: some View {
        if let asset = Self.assetName(for: product, size: size) {
            Image(Self.bundled(asset))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    /// The large set is named after the firmware art it stands in for, so one product-to-icon mapping serves both.
    static func assetName(for product: AgentProduct, size: CGFloat) -> String? {
        assetName(for: product).map { size > Theme.Layout.settingsRowIconSize ? $0 + "Large" : $0 }
    }

    /// The surface picks only between the two Codex codes, which the firmware draws with one icon.
    static func assetName(for product: AgentProduct) -> String? {
        assetName(for: AgentTaskBoardProjection.providerCode(for: product, surface: .unknown))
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

    /// A mapped asset that is not in the bundle is a broken build: the catalog lacks the export's output or the large image.
    private static func bundled(_ asset: String) -> String {
        guard NSImage(named: NSImage.Name(asset)) != nil else {
            preconditionFailure("Missing agent icon asset \(asset) in Assets.xcassets (AgentIcons is exported by "
                + "Scripts/firmware-screen/export_agent_icons.py, AgentIconsLarge is added by hand)")
        }
        return asset
    }
}
