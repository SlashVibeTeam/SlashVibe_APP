import Testing
@testable import SlashVibeInfrastructure

@Suite
struct FocusedAgentTaskStopPolicyTests {
    @Test
    func codexRequiresFocusedInput() throws {
        let policy = try #require(FocusedAgentTaskStopPolicy(rawValue: "com.openai.codex"))
        #expect(policy.escapePressCount(isTextInput: true) == 2)
        #expect(policy.escapePressCount(isTextInput: false) == nil)
    }

    @Test
    func claudeCodeUsesSingleEscapeOnlyForFocusedInputAndCodeContext() throws {
        let policy = try #require(FocusedAgentTaskStopPolicy(rawValue: "com.anthropic.claudefordesktop"))
        #expect(policy.escapePressCount(
            isTextInput: true,
            contextURL: "app://localhost/epitaxy/local_test",
            contextTitle: "Test - Claude Code"
        ) == 1)
        #expect(policy.escapePressCount(
            isTextInput: false,
            contextURL: "app://localhost/epitaxy/local_test",
            contextTitle: "Test - Claude Code"
        ) == nil)
    }

    @Test(arguments: [
        "https://claude.ai/chat/test",
        "app://localhost/chat/test",
        "app://localhost/cowork/test",
        "app://other/epitaxy/test",
        "app://localhost/epitaxy/"
    ])
    func unrelatedClaudeContextsAreExcluded(url: String) throws {
        let policy = try #require(FocusedAgentTaskStopPolicy(rawValue: "com.anthropic.claudefordesktop"))
        #expect(policy.escapePressCount(
            isTextInput: true,
            contextURL: url,
            contextTitle: "Test - Claude Code"
        ) == nil)
    }

    @Test
    func missingCodeTitleAndUnknownApplicationAreExcluded() throws {
        let claude = try #require(FocusedAgentTaskStopPolicy(rawValue: "com.anthropic.claudefordesktop"))
        #expect(claude.escapePressCount(
            isTextInput: true,
            contextURL: "app://localhost/epitaxy/local_test",
            contextTitle: "Claude"
        ) == nil)
        #expect(FocusedAgentTaskStopPolicy(rawValue: "com.google.Chrome") == nil)
    }
}
