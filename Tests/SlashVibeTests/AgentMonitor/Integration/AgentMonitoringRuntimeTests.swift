import Foundation
import SlashVibeApplication
import SlashVibeDomain
import Testing
@testable import SlashVibeApp

/// The monitoring runtime as the product assembles it (`AgentMonitoringRuntime`), with the hook lane live: what a suspend does to
/// Agent Monitoring and what the resume after it brings back, as the agent and the outside world see it. This is the suspend and
/// resume the launch gate runs while the onboarding guide is run again (docs/pitfalls/suspend-resume-silent-death.md).
///
/// Entry: the runtime's lifecycle verbs, the agent's monitoring switch, and the hook stdin Claude Code hands to its hook
/// command (`HookLaneScenario`, `ClaudeDataPlaneScenario`). Exit: the socket the agent's hooks connect to, the JSON the relay
/// prints for the agent, the published snapshot, the completion notifications the outside world receives, and the reason the
/// agent's row shows.
@Suite
@MainActor
struct AgentMonitoringRuntimeTests {

    @Test(.bug(id: "sign-out-leaves-a-question-answerable-without-a-route",
               "After the runtime is suspended and resumed a question keeps its answer control, and answering it fails: the handler that revoked its route stopped on the lane's generation change, before it reported the revocation"))
    func afterSuspendAndResumeTheLaneCarriesTheAgentsEventsAndTheUsersAnswersAgain() async throws {
        let scenario = try await HookLaneScenario.start(jumpPort: RecordingJumpExecutor())
        let coordinator = scenario.lane.coordinator
        let sessionID = HookLaneScenario.sessionID
        try await withTeardown({ await scenario.stop() }) {
            // Claude submits a prompt and a tool starts; then it asks, and this hook blocks until the answer comes back.
            try await scenario.openTurnAndStartTool(promptLine: 30, toolLine: 31)
            let askingRelay = try await scenario.blockingRelay(line: 32, event: "PermissionRequest")
            let asked = await eventuallyHolds("the question is on the card and can be answered") {
                await Self.question(on: coordinator, sessionID: sessionID)?.responseCapability == .writeBack
            }
            if !asked {
                let report = await scenario.cardReport()
                Issue.record(Comment(rawValue: report))
            }
            try #require(asked)

            // The gate suspends the runtime, as it does while the onboarding guide is run again.
            await scenario.runtime.suspend()

            // The lane is closed to the agent: a hook that arrives now has no socket to connect to, ...
            #expect(!FileManager.default.fileExists(atPath: scenario.claudeSocket.path))
            // ... and the hook that waited for an answer is let go with none, so the agent is not left waiting on an app that has stopped monitoring it.
            let released = try await askingRelay.finish()
            #expect(released.exitStatus == 0, "relay stderr: \(String(decoding: released.stderr, as: UTF8.self))")
            #expect(released.stdout.isEmpty)
            // The question stays on the card, and can no longer be answered from there.
            let afterSuspend = await Self.question(on: coordinator, sessionID: sessionID)
            #expect(afterSuspend?.responseCapability == .sourceOnly)

            // The guide completes: the gate starts the runtime again, and the lane is open to the agent as before.
            try await scenario.resume()

            // The agent's hooks reach the lane again, and the user's answer reaches the agent again: Claude submits a prompt, a tool
            // starts and asks permission, ...
            try await scenario.openTurnAndStartTool(promptLine: 11, toolLine: 12)
            let permissionRelay = try await scenario.blockingRelay(line: 13, event: "PermissionRequest")
            let requested = await eventuallyHolds("the permission request is on the card and can be answered") {
                await Self.approval(on: coordinator, sessionID: sessionID)?.responseCapability == .writeBack
            }
            if !requested {
                let report = await scenario.cardReport()
                Issue.record(Comment(rawValue: report))
            }
            try #require(requested)
            // ... the user approves, and the agent reads the decision.
            let approval = try #require(await Self.approval(on: coordinator, sessionID: sessionID))
            try await coordinator.submit(ApprovalSubmission(request: approval, decision: .approve))
            let decision = try await permissionRelay.finish()
            #expect(decision.exitStatus == 0, "relay stderr: \(String(decoding: decision.stderr, as: UTF8.self))")
            #expect((decision.hookSpecificOutput?["decision"] as? [String: Any])?["behavior"] as? String == "allow")

            // The tool ends, the turn completes, and the outside world hears of it.
            try await scenario.observe(line: 14, event: "PostToolUse")
            try await scenario.observe(line: 15, event: "Stop")
            let notified = await eventuallyHolds("the completed turn reaches the completion port") {
                await scenario.hasNotifiedCompletedTurn(of: sessionID)
            }
            try #require(notified)

            // Process exit: the runtime shuts down, and a reader of the lane's snapshots is let go. What was published before is
            // delivered first; the stream ends after it.
            let snapshots = Arrivals(await coordinator.makeSnapshotStream())
            let reading = await eventuallyHolds("the reader has the lane's latest snapshot") { !snapshots.values.isEmpty }
            try #require(reading)
            await scenario.stop()
            // Exit drains what the sources still hold before it ends the stream, and that takes longer under a full run's load.
            let ended = await eventuallyHolds("the lane's snapshot stream ends on exit", timeout: .seconds(10)) { snapshots.isEnded }
            try #require(ended)
        }
    }

    @Test
    func revokingClaudeReleasesThePendingRelayAndAFreshHolderCannotRestoreItsAnswerControl() async throws {
        let scenario = try await ClaudeDataPlaneScenario.start()
        let lane = scenario.lane
        let coordinator = lane.lane.coordinator
        let store = lane.lane.hookIntegration
        let id = HookLaneScenario.sessionID
        try await withTeardown({ await scenario.stop() }) {
            try await lane.openTurnAndStartTool(promptLine: 30, toolLine: 31)
            let relay = try await lane.blockingRelay(line: 32, event: "PermissionRequest")
            try #require(await eventuallyHolds("the question has a live relay") {
                await Self.question(on: coordinator, sessionID: id)?.responseCapability == .writeBack
            })

            store.setEnabled(false, for: .claudeCode)
            try #require(await eventuallyHolds("revoking consent hides the card") {
                await coordinator.latestSnapshot()?.presences[id] == nil
            })
            let result = try await relay.finish()
            #expect(result.exitStatus == 0)
            #expect(result.stdout.isEmpty)

            store.setEnabled(true, for: .claudeCode)
            try #require(await eventuallyHolds("the held session returns without the old relay", timeout: .seconds(20)) {
                await Self.question(on: coordinator, sessionID: id)?.responseCapability == .sourceOnly
            })
        }
    }

    @Test(.bug(id: "agent-turned-off-during-setup-keeps-its-sessions",
               "An agent turned off while the onboarding guide is run again keeps its sessions on the list and on the device afterwards"))
    func anAgentTurnedOffWhileTheRuntimeIsSuspendedHasNoSessionOnTheCardAfterTheResume() async throws {
        let scenario = try await ClaudeDataPlaneScenario.start()
        let lane = scenario.lane.lane
        try await withTeardown({ await scenario.stop() }) {
            let shown = await eventuallyHolds("the session is on the card") { await scenario.mainTurn() != nil }
            try #require(shown)

            await scenario.runtime.suspend()
            lane.hookIntegration.setEnabled(false, for: .claudeCode)
            while lane.hookIntegration.isInFlight(.claudeCode) { await Task.yield() }
            try #require(!lane.hookIntegration.isEnabled(.claudeCode))
            try #require(await scenario.mainTurn() != nil, "a suspended runtime leaves the card as it is")

            try await scenario.resume()

            let gone = await eventuallyHolds("the session of the agent that is off leaves the card") {
                await lane.coordinator.latestSnapshot()?.presences[ClaudeDataPlaneScenario.sessionID] == nil
            }
            #expect(gone)
        }
    }

    @Test
    func afterAStartTheAgentThatCouldNotBeConnectedSaysWhy() async throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("sv-badsettings-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hooks = try HookLaneScenario.claudeHooks(in: directory)
        let settings = Data("{ \"theme\": ".utf8)
        try settings.write(to: URL(fileURLWithPath: hooks.configPath))

        let scenario = try await HookLaneScenario.start(
            jumpPort: RecordingJumpExecutor(), consented: [.claudeCode], hooks: [hooks])
        try await withTeardown({ await scenario.stop() }) {
            #expect(scenario.lane.hookIntegration.lastFailureText(for: .claudeCode) == L10n.Notices.Agent.claudeSettingsInvalid)
            #expect(scenario.lane.hookIntegration.isEnabled(.claudeCode))
            let onDisk = try Data(contentsOf: URL(fileURLWithPath: hooks.configPath))
            #expect(onDisk == settings)
        }
    }

    /// The user turned hooks off in Codex's own configuration, and only they can undo it. The switch is their consent, so it stays
    /// on with the reason beside it, and the check after they remove the line connects Codex with nothing to turn on again.
    @Test
    func codexStaysSwitchedOnWhileItsHooksAreTurnedOffAndConnectsOnceTheyAreNot() async throws {
        try await Self.withDirectory { directory in
            let hooks = try HookLaneScenario.codexHooks(in: directory)
            let flagPath = try #require(hooks.featureFlagPath)
            try "[features]\nhooks = false\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
            let scenario = try await HookLaneScenario.start(
                jumpPort: RecordingJumpExecutor(), consented: [.codex], hooks: [hooks])
            let integration = scenario.lane.hookIntegration
            try await withTeardown({ await scenario.stop() }) {
                for _ in 1...3 { await Self.checkHooks(of: scenario, provider: .codex) }

                #expect(integration.isEnabled(.codex))
                #expect(integration.lastFailureText(for: .codex) == L10n.AppOnboarding.onboardingAgentCodexHooksDisabled)

                try "[features]\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
                await Self.checkHooks(of: scenario, provider: .codex)

                #expect(integration.isEnabled(.codex))
                #expect(integration.lastFailureText(for: .codex) == nil)
                #expect(try String(contentsOfFile: hooks.configPath, encoding: .utf8).contains("# slashvibe-codex-managed"))
            }
        }
    }

    @Test
    func anAgentWhoseSettingsCannotBeReadIsSwitchedOffAfterTwoChecks() async throws {
        try await Self.withDirectory { directory in
            let hooks = try HookLaneScenario.claudeHooks(in: directory)
            try Data("{}".utf8).write(to: URL(fileURLWithPath: hooks.configPath))
            #expect(chmod(hooks.configPath, 0) == 0)
            let scenario = try await HookLaneScenario.start(
                jumpPort: RecordingJumpExecutor(), consented: [.claudeCode], hooks: [hooks])
            let integration = scenario.lane.hookIntegration
            try await withTeardown({ await scenario.stop() }) {
                await Self.checkHooks(of: scenario, provider: .claudeCode)
                #expect(integration.isEnabled(.claudeCode))
                await Self.checkHooks(of: scenario, provider: .claudeCode)
                #expect(!integration.isEnabled(.claudeCode))
            }
        }
    }

    /// Switching off failed on a settings file that could not be read. Once the user has fixed the file, the check finds every
    /// hook in place and has nothing to repair.
    @Test
    func aFailureTheUserFixedByHandLeavesTheAgentsRowAtTheNextCheck() async throws {
        try await Self.withDirectory { directory in
            let hooks = try HookLaneScenario.claudeHooks(in: directory)
            let scenario = try await HookLaneScenario.start(
                jumpPort: RecordingJumpExecutor(), consented: [.claudeCode], hooks: [hooks])
            let integration = scenario.lane.hookIntegration
            try await withTeardown({ await scenario.stop() }) {
                #expect(chmod(hooks.configPath, 0) == 0)
                integration.setEnabled(false, for: .claudeCode)
                while integration.isInFlight(.claudeCode) { await Task.yield() }
                try #require(integration.lastFailureText(for: .claudeCode) != nil)

                #expect(chmod(hooks.configPath, 0o600) == 0)
                await Self.checkHooks(of: scenario, provider: .claudeCode)

                #expect(integration.isEnabled(.claudeCode))
                #expect(integration.lastFailureText(for: .claudeCode) == nil)
            }
        }
    }

    // MARK: - Helpers

    private static func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("sv-hookcheck-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    /// One round of the check that runs every minute, with the shutoff it may start.
    private static func checkHooks(of scenario: HookLaneScenario, provider: HookIntegrationStore.Provider) async {
        await scenario.runtime.runHookHealthPass()
        while scenario.lane.hookIntegration.isInFlight(provider) { await Task.yield() }
    }

    /// The question waiting on the session's card.
    private static func question(
        on coordinator: AgentMonitorCoordinator, sessionID: SessionID
    ) async -> QuestionRequest? {
        await coordinator.latestSnapshot()?.presences[sessionID]?.inputInbox.pendingQuestions.first
    }

    /// The permission request waiting on the session's card.
    private static func approval(
        on coordinator: AgentMonitorCoordinator, sessionID: SessionID
    ) async -> ApprovalRequest? {
        await coordinator.latestSnapshot()?.presences[sessionID]?.inputInbox.pendingApprovals.first
    }
}
