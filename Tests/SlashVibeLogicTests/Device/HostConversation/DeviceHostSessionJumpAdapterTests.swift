import Foundation
import SlashVibeDeviceProtocols
import Testing
import SlashVibeDomain
@testable import SlashVibeInfrastructure

@Suite
struct DeviceHostSessionJumpAdapterTests {
    private let url = "claude://resume?session=gui-session"
    private let anchor = JumpAnchor.application(.claudeDesktopSession(sessionID: "cli-session"))

    @Test(.bug(id: "cancelled-claude-handoff", "A revoked Screen jump could still open Claude or focus its composer"))
    func revokedHandoffDoesNotSubmitAURLAfterLookupReturns() async throws {
        let calls = HandoffCalls()
        let pause = await ScrollProbePause()
        let adapter = calls.adapter { _ in
            await pause.wait()
            return "gui-session"
        }
        let jump = Task { try await adapter.open(anchor) }
        try #require(await eventuallyHolds { await pause.entered })
        jump.cancel()
        await pause.resume()
        await #expect(throws: JumpAnchorExecutionError.executionFailed) { try await jump.value }
        #expect(await calls.events.isEmpty)
    }

    @Test(arguments: [false, true])
    func revokedHandoffAfterOpeningNeverBindsTheScrollTarget(duringFocus: Bool) async {
        let calls = HandoffCalls()
        let adapter = calls.adapter(cancelAfter: duringFocus ? "focus:gui-session" : url)
        let jump = Task { try await adapter.open(anchor) }
        await #expect(throws: JumpAnchorExecutionError.executionFailed) { try await jump.value }
        #expect(await calls.events == (duringFocus ? [url, "focus:gui-session"] : [url]))
    }

    @Test(.bug(id: "claude-handoff-resolved-twice", "Claude could open a different session than the one selected for focus"))
    func navigationFocusAndScrollingUseTheSameSessionEvenWhenTheStoreChanges() async throws {
        let calls = HandoffCalls()
        let adapter = calls.adapter { id in
            #expect(id == "cli-session")
            return await calls.resolve()
        }
        try await adapter.open(anchor)
        #expect(await calls.events == ["claude://resume?session=first", "focus:first", "bind:cli-session:first"])
    }

    @Test func unresolvedClaudeSessionDoesNotOpenApplicationOrFocusOldSession() async {
        let calls = HandoffCalls()
        let adapter = calls.adapter { _ in nil }
        await #expect(throws: JumpAnchorExecutionError.targetNotFound) { try await adapter.open(anchor) }
        #expect(await calls.events.isEmpty)
    }

    @Test func acceptedURLWithoutReadyComposerIsNotSuccessfulHandoff() async {
        let calls = HandoffCalls()
        let adapter = calls.adapter(ready: false)
        await #expect(throws: JumpAnchorExecutionError.executionFailed) { try await adapter.open(anchor) }
        #expect(await calls.events == [url, "focus:gui-session"])
    }

    @Test func failedNavigationNeverFocusesComposer() async {
        let calls = HandoffCalls()
        let adapter = calls.adapter(opens: false)
        await #expect(throws: JumpAnchorExecutionError.hostUnavailable) { try await adapter.open(anchor) }
        #expect(await calls.events == [url])
    }

    @Test func otherHostsKeepExistingNavigation() async throws {
        let calls = HandoffCalls()
        let adapter = calls.adapter { _ in
            Issue.record("Other hosts must not resolve Claude sessions")
            return nil
        }
        try await adapter.open(.application(.application(.claudeDesktop)))
        #expect(await calls.events == ["activate:com.anthropic.claudefordesktop"])
    }

    @Test(arguments: [
        ("https://claude.ai/epitaxy/local_GUI", true),
        ("app://localhost/epitaxy/local_GUI", true),
        ("app://localhost.evil.example/epitaxy/local_GUI", false),
        ("https://localhost/epitaxy/local_GUI", false),
        ("https://claude.ai/epitaxy/local_other", false),
        ("https://claude.ai/chat/GUI", false),
        ("https://claude.ai/epitaxy/local_GUI/other", false),
        ("https://claude.ai.evil.example/epitaxy/local_GUI", false),
        ("http://claude.ai/epitaxy/local_GUI", false)
    ])
    func composerMustBelongToExactCodeSession(_ value: (String, Bool)) throws {
        let url = try #require(URL(string: value.0))
        #expect(ClaudeDesktopSessionFocus.matchesSession(contextURL: url, guiSessionID: "GUI") == value.1)
        #expect(ClaudeDesktopSessionFocus.matchesSession(contextURL: url, guiSessionID: "local_GUI") == value.1)
    }

    enum Looking: CaseIterable, Sendable {
        case atTheConversation
        case atALockedScreen
        case atDisplaysThatSleep
        case atAnotherApp
        case atAnotherConversation
        case withAnUnreadableLockState
        case withUnreadableDisplays
        case withoutAccessibilityPermission
        case atAnUnreadablePage
    }

    @Test(arguments: Looking.allCases)
    func conversationIsInFrontOnlyWhenEveryReadingSaysTheUserSeesIt(_ looking: Looking) {
        let login: [String: Any]? = switch looking {
        case .atALockedScreen: ["CGSSessionScreenIsLocked": true]
        case .withAnUnreadableLockState: nil
        default: [:]
        }
        let displays: HostDisplayPowerState? = switch looking {
        case .atDisplaysThatSleep: .asleep
        case .withUnreadableDisplays: nil
        default: .awake
        }
        let page: String? = switch looking {
        case .atAnUnreadablePage: nil
        case .atAnotherConversation: "app://localhost/epitaxy/local_other"
        default: "app://localhost/epitaxy/local_GUI"
        }

        let sight = ClaudeDesktopSessionFocus.sight(
            guiSessionID: "local_GUI", login: login, displays: displays,
            frontmostBundleID: looking == .atAnotherApp ? "com.apple.finder" : "com.anthropic.claudefordesktop",
            trusted: looking != .withoutAccessibilityPermission, pageURL: { page.flatMap(URL.init(string:)) })

        #expect((sight == .inFront) == (looking == .atTheConversation))
    }

    @Test(arguments: [
        ("AXTextArea", true, true, true),
        ("AXTextArea", false, true, false),
        ("AXTextArea", true, false, false),
        ("AXTextField", true, true, false),
        ("AXStaticText", true, true, false)
    ])
    func focusedComposerMustBeAnEnabledEditableTextArea(_ value: (String, Bool, Bool, Bool)) throws {
        let url = try #require(URL(string: "app://localhost/epitaxy/local_GUI"))
        #expect(ClaudeDesktopSessionFocus.acceptsComposer(role: value.0, enabled: value.1,
            valueSettable: value.2, contextURL: url, guiSessionID: "GUI") == value.3)
        #expect(!ClaudeDesktopSessionFocus.acceptsComposer(role: value.0, enabled: value.1,
            valueSettable: value.2, contextURL: url, guiSessionID: "other"))
    }
}

private actor HandoffCalls {
    private var lookups = 0
    private(set) var events: [String] = []

    func resolve() -> String {
        lookups += 1
        return lookups == 1 ? "first" : "second"
    }

    private func record(_ event: String) { events.append(event) }

    nonisolated func adapter(
        opens: Bool = true,
        ready: Bool = true,
        cancelAfter: String? = nil,
        resolve: @escaping @Sendable (String) async -> String? = { _ in "gui-session" }
    ) -> DeviceHostSessionJumpAdapter {
        let executor = JumpAnchorExecutor(calls: JumpPlatformCalls(
            runAppleScript: { _ in .failed },
            activate: { id in await self.record("activate:\(id)"); return true },
            openURL: { url in
                await self.record(url.absoluteString)
                if cancelAfter == url.absoluteString { withUnsafeCurrentTask { $0?.cancel() } }
                return opens
            },
            runProcess: { _, _ in false }
        ), claudeGuiSessionIdResolver: resolve, openCodeTuiResolver: { _ in nil })
        return DeviceHostSessionJumpAdapter(executor: executor, focusClaudeSession: { id in
            await self.record("focus:\(id)")
            if cancelAfter == "focus:\(id)" { withUnsafeCurrentTask { $0?.cancel() } }
            return ready
        }, bindClaudeSession: { cli, gui in
            await self.record("bind:\(cli):\(gui)")
        })
    }
}
