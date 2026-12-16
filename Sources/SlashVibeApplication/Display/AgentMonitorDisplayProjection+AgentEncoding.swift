import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Which agents the device dashboard shows, and how each is encoded for the firmware (design/perception.md "Display formula",
/// design/agents/opencode.md "Presentation").
extension AgentMonitorDisplayProjection {

    /// Whether the device dashboard shows an agent's sessions. The switch is exhaustive, so an agent added to `AgentProduct` says
    /// whether the dashboard shows it.
    static func showsOnBoard(_ product: AgentProduct) -> Bool {
        switch product {
        case .claudeCode, .codex, .openCode, .grokBot: true
        }
    }

    static func productKey(_ product: AgentProduct) -> String {
        switch product {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .openCode: "opencode"
        case .grokBot: "grok"
        }
    }

    static func providerCode(for presence: AgentPresence) -> ScreenTaskProviderCode {
        switch presence.id.product {
        case .claudeCode: .claudeCode
        case .codex:
            switch presence.surface {
            case .cli, .daemonCLI: .codexCLI
            case .gui: .codexApp
            // An unknown surface is treated as GUI (design/agents/codex.md "Yield rule"); 2 and 5 share the Codex icon on the device.
            case .unknown: .codexApp
            }
        case .openCode: .openCode
        case .grokBot: .grokBot
        }
    }

    static func fallbackTitle(for product: AgentProduct) -> String {
        switch product {
        case .claudeCode: "Claude task"
        case .codex: "Codex task"
        case .openCode: "OpenCode task"
        case .grokBot: "Grok task"
        }
    }
}
