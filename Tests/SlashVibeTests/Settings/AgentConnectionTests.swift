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

    @Test
    func homePromptConnectsTheAgentsItsCopyNames() {
        // The prompt's copy names Claude Code and Codex (`AgentConsentBanner`); OpenCode is turned on only from settings.
        #expect(HookIntegrationStore.Provider.allCases.filter(\.connectedByPrompt) == [.claudeCode, .codex])
    }
}
