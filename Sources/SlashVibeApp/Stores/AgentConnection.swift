import SlashVibeDomain

/// How an agent connects to SlashVibe, and so how Settings › Agent connections shows it
/// (design/data-plane.md "Where an agent is registered").
enum AgentConnection: Equatable {
    /// Through its hooks. The row's switch is the user's consent to install and remove them.
    case hooks(HookIntegrationStore.Provider)

    /// By reading the agent's local records only. The row's switch starts and stops the reading and needs no consent.
    case readOnly
}

extension AgentProduct {
    /// The agent's name as the user reads it.
    var displayName: String {
        switch connection {
        case .hooks(let provider): provider.displayName
        case .readOnly: "Grok Bot"
        }
    }

    /// The switch is exhaustive: an agent added to `AgentProduct` says how it connects before the settings page builds again.
    var connection: AgentConnection {
        switch self {
        case .claudeCode: .hooks(.claudeCode)
        case .codex: .hooks(.codex)
        case .openCode: .hooks(.openCode)
        case .grokBot: .readOnly
        }
    }
}
