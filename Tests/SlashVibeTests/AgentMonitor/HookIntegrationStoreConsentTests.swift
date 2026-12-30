import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SlashVibeInfrastructure
@testable import SlashVibeApp
import Testing

/// HookIntegrationStore: what a new install and an older one start with, and what a switch and a reconcile do
/// (docs/modules/App/persistent-state.md; design/mechanisms.md "Hook installation").
@Suite @MainActor struct HookIntegrationStoreConsentTests {

    private let consentKey = "agentIntegration.enabledProviders"
    private let grokBotKey = "agentIntegration.grokBotEnabled"

    /// For assertions on what the preferences hold: an installer that knows no provider touches no file.
    private func makeStore(
        defaults: UserDefaults
    ) -> HookIntegrationStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hook-store-consent-\(UUID().uuidString)", isDirectory: true)
        let installer = HookInstaller(
            relayBundledURL: dir.appendingPathComponent("bundled-relay"),
            relayDestinationURL: dir.appendingPathComponent("hook-relay"),
            manifestURL: dir.appendingPathComponent("hook-manifest.json"),
            providers: [],
            slashvibeVersion: "test"
        )
        return HookIntegrationStore(defaults: defaults, installer: installer)
    }

    @Test
    func failedUninstallRevokesTheInspectionButKeepsPersistedConsent() async {
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set(["claude"], forKey: consentKey)
        let store = makeStore(defaults: ephemeral.defaults)
        let old = AgentMonitoringActivation()
        #expect(await store.settledConsent(for: old) == ["claude"])
        store.setEnabled(false, for: .claudeCode)
        #expect(!old.isValid)
        let fresh = AgentMonitoringActivation()
        #expect(await store.settledConsent(for: fresh) == ["claude"])
        #expect(store.lastFailureText(for: .claudeCode) != nil)
        #expect(makeStore(defaults: ephemeral.defaults).isEnabled(.claudeCode))
        store.setEnabled(true, for: .codex)
        #expect(!fresh.isValid)
        _ = await store.settledConsent(for: .init())
    }

    private func finishOnboarding(_ defaults: UserDefaults, skipped: Bool) {
        OnboardingStateStore(defaults: defaults, screenRecordingGrantedAtLaunch: false).finishTutorial(skipped: skipped)
    }

    @Test
    func aNewInstallHasEverythingOffAndNothingWritten() async throws {
        let sandbox = try Sandbox()
        let claude = sandbox.mirroring(try #require(AgentProduct.claudeCode.hookSpec))
        let codex = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let installer = sandbox.installer([claude, codex])
        let store = HookIntegrationStore(defaults: makeEphemeralDefaults().defaults, installer: installer)

        #expect(store.enabledProviders.isEmpty)
        #expect(!store.grokBotEnabled)
        // What the launch does with the consent set.
        _ = try await launchCheck(installer, store.enabledProviders)
        for path in [claude.configPath, codex.configPath, sandbox.relay.path] {
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test(.bug(id: "new-install-read-as-older",
               "A new install that turned no agent on had Claude Code and Codex connected on the launch after onboarding"),
          arguments: [true, false])
    func finishingOnboardingWithNothingTurnedOnLeavesEverythingOffOnTheNextLaunch(skipped: Bool) {
        let ephemeral = makeEphemeralDefaults()
        _ = makeStore(defaults: ephemeral.defaults)
        finishOnboarding(ephemeral.defaults, skipped: skipped)

        let next = makeStore(defaults: ephemeral.defaults)

        #expect(next.enabledProviders.isEmpty)
        #expect(!next.grokBotEnabled)
    }

    @Test
    func theOneAgentTurnedOnBeforeARelaunchMidwayStaysTheOnlyOne() async throws {
        let sandbox = try Sandbox()
        let claude = sandbox.mirroring(try #require(AgentProduct.claudeCode.hookSpec))
        let codex = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let defaults = makeEphemeralDefaults().defaults
        let store = HookIntegrationStore(defaults: defaults, installer: sandbox.installer([claude, codex]))

        store.setEnabled(true, for: .codex)
        while store.isInFlight(.codex) { await Task.yield() }
        let installer = sandbox.installer([claude, codex])
        let relaunched = HookIntegrationStore(defaults: defaults, installer: installer)
        _ = try await launchCheck(installer, relaunched.enabledProviders)
        finishOnboarding(defaults, skipped: false)

        let next = makeStore(defaults: defaults)
        #expect(next.enabledProviders == ["codex"])
        #expect(!next.grokBotEnabled)
        #expect(sandbox.managedText(codex).contains("slashvibe"))
        #expect(!FileManager.default.fileExists(atPath: claude.configPath))
    }

    /// Installs from the "all on by default" period stored no choice and already have Claude Code and Codex connected: those
    /// stay, also after onboarding is run again, and no other agent is turned on for them.
    @Test
    func anOlderInstallWithNoStoredChoiceKeepsClaudeCodeCodexAndGrokBot() {
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set(true, forKey: OnboardingStateStore.completionStorageKey)
        let store = makeStore(defaults: ephemeral.defaults)
        #expect(store.enabledProviders == ["claude", "codex"])
        #expect(store.grokBotEnabled)

        OnboardingStateStore(defaults: ephemeral.defaults, screenRecordingGrantedAtLaunch: false).resetForRerun()

        let rerun = makeStore(defaults: ephemeral.defaults)
        #expect(rerun.enabledProviders == ["claude", "codex"])
        #expect(rerun.grokBotEnabled)
    }

    /// A stored choice holds, an empty one included, and an install that never stored the Grok Bot switch keeps it on.
    @Test(arguments: [["codex"], []])
    func anOlderInstallKeepsItsStoredChoice(stored: [String]) {
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set(true, forKey: OnboardingStateStore.completionStorageKey)
        ephemeral.defaults.set(stored, forKey: consentKey)

        let store = makeStore(defaults: ephemeral.defaults)

        #expect(store.enabledProviders == Set(stored))
        #expect(store.grokBotEnabled)
    }

    @Test
    func grokBotsSwitchPersistsOutsideTheConsentSet() {
        let ephemeral = makeEphemeralDefaults()
        let store = makeStore(defaults: ephemeral.defaults)
        var callbacks = 0
        store.onConsentChanged = { _ in callbacks += 1 }

        store.setGrokBotEnabled(true)
        #expect(store.grokBotEnabled)
        #expect(callbacks == 1)
        #expect(ephemeral.defaults.stringArray(forKey: consentKey) == [])
        #expect(makeStore(defaults: ephemeral.defaults).grokBotEnabled)

        store.setGrokBotEnabled(true)
        #expect(callbacks == 1)

        // A switch value already there on a new install is the user's and is not overwritten.
        let seeded = makeEphemeralDefaults()
        seeded.defaults.set(true, forKey: grokBotKey)
        #expect(makeStore(defaults: seeded.defaults).grokBotEnabled)
    }

    /// The startup check and the patrol connect agents with no switch operation. When one cannot be connected, its row says why
    /// (here, the user turned hooks off in Codex's config.toml). A round that connects it clears the reason and withdraws the
    /// notice still waiting for the window (design/mechanisms.md "Hook installation").
    @Test
    func aFailedReconcileShowsItsRealReasonUntilARoundConnects() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        try "[features]\nhooks = false\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        let installer = sandbox.installer([spec])
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([HookIntegrationStore.Provider.codex.rawValue], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        let notices = NoticeCenter()
        store.notices = notices

        let failing = try await launchCheck(installer, store.enabledProviders)
        store.present(failing)
        #expect(store.isEnabled(.codex))
        #expect(store.lastFailureText(for: .codex) == L10n.AppOnboarding.onboardingAgentCodexHooksDisabled)

        try "[features]\nhooks = true\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        let fixed = try await launchCheck(installer, store.enabledProviders)
        store.present(fixed)
        #expect(store.lastFailureText(for: .codex) == nil)
        #expect(sandbox.managedText(spec).contains("slashvibe"))
        notices.setWindowVisible(true)
        #expect(notices.snapshot.entries.isEmpty)
    }

    /// A handler the user turned off from Codex's `/hooks` is theirs to turn on again: the switch stays on however often the
    /// patrol finds it, the row says where to do that, and the round after they do takes the text and the notice away.
    @Test(.bug(id: "codex-disabled-hook-reads-as-connected", "A hook turned off in Codex left the switch reading connected"))
    func aHookTurnedOffInCodexShowsOnTheRowUntilTheUserTurnsItBackOn() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        let installer = sandbox.installer([spec])
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([String](), forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        let notices = NoticeCenter()
        store.notices = notices
        store.setEnabled(true, for: .codex)
        while store.isInFlight(.codex) { await Task.yield() }
        let connected = try String(contentsOfFile: flagPath, encoding: .utf8)
        try turningOneHandlerOff(connected, spec).write(toFile: flagPath, atomically: true, encoding: .utf8)

        for _ in 0..<3 {
            let round = try #require(await installer.maintainHooks(
                consentedProviders: store.enabledProviders, startup: false, during: .init()))
            store.present(round.providers)
            #expect(round.unhealthy.isEmpty)
        }

        #expect(store.isEnabled(.codex))
        #expect(store.lastFailureText(for: .codex) == L10n.AppOnboarding.onboardingAgentCodexHookTurnedOff)

        try connected.write(toFile: flagPath, atomically: true, encoding: .utf8)
        let round = try #require(await installer.maintainHooks(
            consentedProviders: store.enabledProviders, startup: false, during: .init()))
        store.present(round.providers)

        #expect(store.lastFailureText(for: .codex) == nil)
        notices.setWindowVisible(true)
        #expect(notices.snapshot.entries.isEmpty)
    }

    /// When config.toml does not say whether Codex runs the hooks, the row says that, not connected and not turned off.
    @Test(.bug(id: "codex-hooks-in-doubt-read-as-connected", "A flag that could not be read left the switch reading connected"))
    func hooksLeftInDoubtShowAsUnknownOnTheRowUntilTheFileCanBeRead() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        try "[features]\nhooks = \"no\"\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        let installer = sandbox.installer([spec])
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([HookIntegrationStore.Provider.codex.rawValue], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        let notices = NoticeCenter()
        store.notices = notices
        notices.setWindowVisible(true)

        store.present(try await launchCheck(installer, store.enabledProviders))
        let unknown = L10n.AppOnboarding.onboardingAgentCodexHooksUnknown
        #expect(store.isEnabled(.codex))
        #expect(store.lastFailureText(for: .codex) == unknown)
        #expect(notices.snapshot.entries.flatMap(\.notices).map(\.content.body) == [unknown])

        try "[features]\nhooks = true\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        store.present(try await launchCheck(installer, store.enabledProviders))
        #expect(store.lastFailureText(for: .codex) == nil)
        #expect(notices.snapshot.entries.isEmpty)
    }

    /// The turned-off hook's reason is what the user acts on: it stays through a retry until that has a result, gives way to
    /// what the retry failed on instead, and is gone once the switch is off or on again.
    @Test(.bug(id: "onboarding-agent-switch-flicker",
               "Retrying a failed connection blanked the reason and then showed it again"))
    func theTurnedOffHookReasonStaysUntilARetryOrTheSwitchHasAResult() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        let installer = sandbox.installer([spec])
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([String](), forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        let notices = NoticeCenter()
        store.notices = notices
        notices.setWindowVisible(true)
        func shownNotices() -> [String?] { notices.snapshot.entries.flatMap(\.notices).map(\.content.body) }
        func finishChange() async { while store.isInFlight(.codex) { await Task.yield() } }
        store.setEnabled(true, for: .codex)
        await finishChange()
        let connected = try String(contentsOfFile: flagPath, encoding: .utf8)
        let turnedOff = L10n.AppOnboarding.onboardingAgentCodexHookTurnedOff
        let allOff = L10n.AppOnboarding.onboardingAgentCodexHooksDisabled

        /// Runs a retry over `config`, which leaves `before` on screen while in flight and `after` once it has a result.
        func retry(over config: String, keeps before: String, thenShows after: String?) async throws {
            try config.write(toFile: flagPath, atomically: true, encoding: .utf8)
            store.retryCodexTrust()
            try #require(store.isInFlight(.codex))
            #expect(store.lastFailureText(for: .codex) == before)
            #expect(shownNotices() == [before])
            await finishChange()
            #expect(store.lastFailureText(for: .codex) == after)
            #expect(shownNotices() == (after.map { [$0] } ?? []))
        }

        try turningOneHandlerOff(connected, spec).write(toFile: flagPath, atomically: true, encoding: .utf8)
        store.present(try await launchCheck(installer, store.enabledProviders))
        #expect(store.lastFailureText(for: .codex) == turnedOff)
        try await retry(over: turningOneHandlerOff(connected, spec), keeps: turnedOff, thenShows: turnedOff)
        try await retry(over: "[features]\nhooks = false\n", keeps: turnedOff, thenShows: allOff)
        try await retry(over: connected, keeps: allOff, thenShows: nil)

        try turningOneHandlerOff(connected, spec).write(toFile: flagPath, atomically: true, encoding: .utf8)
        store.present(try await launchCheck(installer, store.enabledProviders))
        store.setEnabled(false, for: .codex)
        try #require(store.isInFlight(.codex))
        #expect(store.lastFailureText(for: .codex) == turnedOff)
        await finishChange()
        #expect(store.lastFailureText(for: .codex) == nil)
        #expect(shownNotices().isEmpty)

        store.setEnabled(true, for: .codex)
        await finishChange()
        #expect(store.isEnabled(.codex))
        #expect(store.lastFailureText(for: .codex) == nil)
    }

    /// The patrol runs every minute: a notice the user closed is not said again while the reason stays the same.
    @Test
    func aClosedNoticeIsNotRepeatedByTheNextRoundThatFailsTheSameWay() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        try "[features]\nhooks = false\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        let installer = sandbox.installer([spec])
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([HookIntegrationStore.Provider.codex.rawValue], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        let notices = NoticeCenter()
        store.notices = notices
        notices.setWindowVisible(true)
        let failing = try await launchCheck(installer, store.enabledProviders)

        store.present(failing)
        notices.dismiss(try #require(notices.snapshot.entries.first).id)
        store.present(failing)

        #expect(notices.snapshot.entries.isEmpty)
    }

    /// The check at launch reapplies the entries of agents it finds in place. A `config.toml` that SlashVibe cannot edit refuses
    /// that, and the installed hooks keep working.
    @Test
    func aConnectedCodexWhoseConfigCannotBeEditedShowsNoFailureAfterTheLaunchCheck() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        let installer = sandbox.installer([spec])
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([String](), forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        let notices = NoticeCenter()
        store.notices = notices
        store.setEnabled(true, for: .codex)
        while store.isInFlight(.codex) { await Task.yield() }
        // The user's own hook, added after connecting: SlashVibe edits no file that holds `[[hooks.…]]` tables.
        let connected = try String(contentsOfFile: flagPath, encoding: .utf8)
        try ("[[hooks.PreToolUse]]\nmatcher = \"Bash\"\n" + connected)
            .write(toFile: flagPath, atomically: true, encoding: .utf8)

        store.present(try await launchCheck(installer, store.enabledProviders))

        #expect(store.lastFailureText(for: .codex) == nil)
        notices.setWindowVisible(true)
        #expect(notices.snapshot.entries.isEmpty)
    }

    @Test(.bug(id: "pending-trust-after-removal",
               "Settings keeps asking for a trust retry after the provider disappears"))
    func removingCodexDuringAPendingTrustClearsTheRetryAfterPatrol() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let installer = sandbox.installer([spec], codexVersion: "codex-cli 0.128.0")
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([HookIntegrationStore.Provider.codex.rawValue], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        store.present(try await launchCheck(installer, store.enabledProviders))
        try #require(store.codexTrustPendingReason != nil)
        let steady = try #require(await installer.maintainHooks(
            consentedProviders: store.enabledProviders, startup: false, during: .init()))
        store.present(steady.providers)
        #expect(store.codexTrustPendingReason != nil)

        let directory = URL(fileURLWithPath: spec.configPath).deletingLastPathComponent()
        try #require(directory.path == sandbox.root.appendingPathComponent("codex").path)
        try FileManager.default.moveItem(at: directory, to: sandbox.root.appendingPathComponent("removed"))
        let round = try #require(await installer.maintainHooks(
            consentedProviders: store.enabledProviders, startup: false, during: .init()))
        store.present(round.providers)

        #expect(round.unhealthy.isEmpty)
        #expect(store.isCLIAbsent(.codex))
        #expect(store.isEnabled(.codex))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(store.codexTrustPendingReason == nil)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let reinstalled = try #require(await installer.maintainHooks(
            consentedProviders: store.enabledProviders, startup: false, during: .init()))
        store.present(reinstalled.providers)
        #expect(!store.isCLIAbsent(.codex))
        #expect(store.codexTrustPendingReason != nil)
    }

    /// A connection that could not write Codex's trust entries (here, a Codex version outside the known range) shows the amber
    /// trust row in Settings, as a switch install does; otherwise Codex would skip the hooks unseen.
    @Test
    func startupTrustPendingShowsInSettings() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let installer = sandbox.installer([spec], codexVersion: "codex-cli 0.128.0")
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([HookIntegrationStore.Provider.codex.rawValue], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        #expect(store.codexTrustPendingReason == nil)

        let result = try await launchCheck(installer, store.enabledProviders)
        store.present(result)

        guard case .unsupportedCodexVersion = store.codexTrustPendingReason else {
            Issue.record("expected the trust row for an unsupported Codex, got \(String(describing: store.codexTrustPendingReason))")
            return
        }
        #expect(store.lastFailureText(for: .codex) == nil)
        #expect(sandbox.managedText(spec).contains("slashvibe"))
    }

    /// The reason and its notice are what the user reads while they try again: they stay until the new attempt has a result.
    @Test(.bug(id: "onboarding-agent-switch-flicker",
               "Retrying a failed connection blanked the reason and then showed it again"))
    func aRetryKeepsTheLastReasonOnScreenUntilItHasAResult() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        try "[features]\nhooks = false\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([String](), forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: sandbox.installer([spec]))
        let notices = NoticeCenter()
        store.notices = notices
        notices.setWindowVisible(true)
        store.setEnabled(true, for: .codex)
        while store.isInFlight(.codex) { await Task.yield() }
        let reason = try #require(store.lastFailureText(for: .codex))

        try "[features]\nhooks = true\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        store.setEnabled(true, for: .codex)
        try #require(store.isInFlight(.codex))
        #expect(store.lastFailureText(for: .codex) == reason)
        #expect(notices.snapshot.entries.flatMap(\.notices).map(\.content.body) == [reason])

        while store.isInFlight(.codex) { await Task.yield() }
        #expect(store.lastFailureText(for: .codex) == nil)
        #expect(notices.snapshot.entries.isEmpty)
    }

    /// The Codex row shows a failure while its switch is on, so a trust retry that works leaves none of the last one's text,
    /// and it keeps that text until it has worked.
    @Test(.bug(id: "onboarding-agent-switch-flicker",
               "Retrying a failed connection blanked the reason and then showed it again"))
    func aTrustRetryThatWorksClearsTheReasonOfTheOneThatFailed() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        try "[features]\nhooks = false\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([HookIntegrationStore.Provider.codex.rawValue], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: sandbox.installer([spec]))

        store.retryCodexTrust()
        while store.isInFlight(.codex) { await Task.yield() }
        #expect(store.isEnabled(.codex))
        #expect(store.lastFailureText(for: .codex) == L10n.AppOnboarding.onboardingAgentCodexHooksDisabled)

        try "[features]\nhooks = true\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        store.retryCodexTrust()
        try #require(store.isInFlight(.codex))
        #expect(store.lastFailureText(for: .codex) == L10n.AppOnboarding.onboardingAgentCodexHooksDisabled)
        while store.isInFlight(.codex) { await Task.yield() }
        #expect(store.lastFailureText(for: .codex) == nil)
    }

    /// A notice posted while the main window is hidden waits for it; one whose failure the user has since fixed by switching the
    /// agent on again must not pop up then.
    @Test
    func aFailureFixedBeforeTheWindowAppearsPopsUpNothing() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        try "[features]\nhooks = false\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([String](), forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: sandbox.installer([spec]))
        let notices = NoticeCenter()
        store.notices = notices

        store.setEnabled(true, for: .codex)
        while store.isInFlight(.codex) { await Task.yield() }
        #expect(!store.isEnabled(.codex))

        try "[features]\nhooks = true\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        store.setEnabled(true, for: .codex)
        while store.isInFlight(.codex) { await Task.yield() }
        #expect(store.isEnabled(.codex))

        notices.setWindowVisible(true)
        #expect(notices.snapshot.entries.isEmpty)
    }

    /// A failure nobody fixed is shown when the window appears, once however many times the switch failed.
    @Test
    func anUnfixedFailureIsShownOnceWhenTheWindowAppears() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.codex.hookSpec))
        let flagPath = try #require(spec.featureFlagPath)
        try "[features]\nhooks = false\n".write(toFile: flagPath, atomically: true, encoding: .utf8)
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([String](), forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: sandbox.installer([spec]))
        let notices = NoticeCenter()
        store.notices = notices

        for _ in 0..<2 {
            store.setEnabled(true, for: .codex)
            while store.isInFlight(.codex) { await Task.yield() }
        }

        notices.setWindowVisible(true)
        #expect(notices.snapshot.entries.flatMap(\.notices).map(\.content.body)
                == [L10n.AppOnboarding.onboardingAgentCodexHooksDisabled])
    }

    /// After two failed repairs the patrol turns the agent off. The row says what to fix as well as that it was turned off, and a
    /// settings file that cannot be read neither keeps the switch on for good nor is changed.
    @Test
    func anAgentTurnedOffByThePatrolSaysWhatToFixAndItsUnreadableFileIsLeftAlone() async throws {
        let sandbox = try Sandbox()
        let spec = sandbox.mirroring(try #require(AgentProduct.claudeCode.hookSpec))
        let original = Data("{\"theme\":\"dark\"}".utf8)
        try original.write(to: URL(fileURLWithPath: spec.configPath))
        #expect(chmod(spec.configPath, 0) == 0)
        defer { chmod(spec.configPath, 0o644) }
        let installer = sandbox.installer([spec])
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set([HookIntegrationStore.Provider.claudeCode.rawValue], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        store.present(try await launchCheck(installer, store.enabledProviders))
        let reason = try #require(store.lastFailureText(for: .claudeCode))

        store.autoDisable(providerNamed: HookIntegrationStore.Provider.claudeCode.rawValue)
        while store.isInFlight(.claudeCode) { await Task.yield() }

        #expect(!store.isEnabled(.claudeCode))
        let shown = try #require(store.lastFailureText(for: .claudeCode))
        // The Settings row shows the first line only.
        #expect(shown.hasPrefix(reason))
        #expect(shown.contains(L10n.AppOnboarding.onboardingAgentAutoDisabled))
        #expect(chmod(spec.configPath, 0o644) == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: spec.configPath)) == original)
    }

    /// `config.toml`, as connecting left it, with one of our handlers turned off from Codex's `/hooks`.
    private func turningOneHandlerOff(_ connected: String, _ spec: HookInstaller.ProviderSpec) throws -> String {
        let header = try #require(connected.range(of: "[hooks.state.\"\(spec.configPath):permission_request:0:0\"]\n"))
        var turnedOff = connected
        turnedOff.insert(contentsOf: "enabled = false\n", at: header.upperBound)
        return turnedOff
    }

    /// The monitoring runtime's check at launch, returning what it hands to the store.
    private func launchCheck(
        _ installer: HookInstaller, _ consented: Set<String>
    ) async throws -> [String: HookInstaller.ProviderResult] {
        try #require(await installer.maintainHooks(consentedProviders: consented, startup: true, during: .init())).providers
    }

    /// Temporary agent configuration roots: no test touches the real ones.
    private struct Sandbox {
        let root: URL
        let bundledRelay: URL
        var relay: URL { root.appendingPathComponent("hook-relay") }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("hook-store-consent-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            bundledRelay = root.appendingPathComponent("bundled-relay")
            try Data("relay".utf8).write(to: bundledRelay)
        }

        func installer(
            _ providers: [HookInstaller.ProviderSpec], codexVersion: String = "codex-cli 0.149.1"
        ) -> HookInstaller {
            HookInstaller(
                relayBundledURL: bundledRelay,
                relayDestinationURL: relay,
                manifestURL: root.appendingPathComponent("hook-manifest.json"),
                providers: providers,
                slashvibeVersion: "test",
                codexVersionProbe: { codexVersion }
            )
        }

        /// The real spec of an agent with a grouped configuration file, with every path moved under this sandbox; the agent's
        /// configuration root exists, as after its CLI ran.
        func mirroring(_ real: HookInstaller.ProviderSpec) -> HookInstaller.ProviderSpec {
            let configRoot = root.appendingPathComponent(real.provider, isDirectory: true)
            try? FileManager.default.createDirectory(at: configRoot, withIntermediateDirectories: true)
            return .init(
                provider: real.provider, configPath: configRoot.appendingPathComponent("config.json").path,
                socketPath: root.appendingPathComponent("\(real.provider).sock").path,
                managedEvents: real.managedEvents, format: real.format,
                featureFlagPath: real.featureFlagPath.map { _ in configRoot.appendingPathComponent("config.toml").path },
                managesHookTrust: real.managesHookTrust,
                statusLineSocketPath: real.statusLineSocketPath.map { _ in root.appendingPathComponent("quota.sock").path }
            )
        }

        /// What the agent reads from SlashVibe: its configuration file.
        func managedText(_ spec: HookInstaller.ProviderSpec) -> String {
            (try? String(contentsOfFile: spec.configPath, encoding: .utf8)) ?? ""
        }
    }

    /// After a toggle operation persists consent, `onConsentChanged` fires (the monitoring runtime starts/stops the data plane accordingly);
    /// the initial value does not go through this path. Goes through the real install/uninstall path (temp directory).
    @Test
    func consentChangeCallbackFiresAfterToggle() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hook-store-consent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let bundledRelay = base.appendingPathComponent("bundled-relay")
        try Data("relay".utf8).write(to: bundledRelay)
        let installer = HookInstaller(
            relayBundledURL: bundledRelay,
            relayDestinationURL: base.appendingPathComponent("hook-relay"),
            manifestURL: base.appendingPathComponent("hook-manifest.json"),
            providers: [
                .init(
                    provider: "claude",
                    configPath: base.appendingPathComponent("claude-settings.json").path,
                    socketPath: "/tmp/hook-store-consent-claude.sock",
                    managedEvents: HookConfigInstaller.claudeManagedEvents,
                    format: .grouped
                ),
                .init(
                    provider: "codex",
                    configPath: base.appendingPathComponent("codex-hooks.json").path,
                    socketPath: "/tmp/hook-store-consent-codex.sock",
                    managedEvents: HookConfigInstaller.codexManagedEvents,
                    format: .grouped
                ),
            ],
            slashvibeVersion: "test"
        )
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set(["claude", "codex"], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)
        var received: [Set<String>] = []
        store.onConsentChanged = { received.append($0) }

        store.setEnabled(false, for: .claudeCode)
        while store.isInFlight(.claudeCode) { await Task.yield() }
        #expect(received.count == 1)
        #expect(received.first == ["codex"])

        store.setEnabled(true, for: .claudeCode)
        while store.isInFlight(.claudeCode) { await Task.yield() }
        #expect(received.count == 2)
        #expect(received.last == ["claude", "codex"])
    }

    /// Failure copy is attributed per provider: a claude install failure's red text does not leak to the codex row;
    /// subsequent normal toggles of codex clear only its own copy.
    @Test
    func failureTextIsScopedToProvider() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hook-store-consent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let bundledRelay = base.appendingPathComponent("bundled-relay")
        try Data("relay".utf8).write(to: bundledRelay)
        // The parent path of the claude config is a regular file: the path exists (passes the CLI-not-installed check) but writing the config
        // is bound to fail, and a real install failure injects the failure copy.
        let blockedParent = base.appendingPathComponent("blocked-parent")
        try Data("file-not-dir".utf8).write(to: blockedParent)
        let installer = HookInstaller(
            relayBundledURL: bundledRelay,
            relayDestinationURL: base.appendingPathComponent("hook-relay"),
            manifestURL: base.appendingPathComponent("hook-manifest.json"),
            providers: [
                .init(
                    provider: "claude",
                    configPath: blockedParent.appendingPathComponent("claude-settings.json").path,
                    socketPath: "/tmp/hook-store-consent-claude.sock",
                    managedEvents: HookConfigInstaller.claudeManagedEvents,
                    format: .grouped
                ),
                .init(
                    provider: "codex",
                    configPath: base.appendingPathComponent("codex-hooks.json").path,
                    socketPath: "/tmp/hook-store-consent-codex.sock",
                    managedEvents: HookConfigInstaller.codexManagedEvents,
                    format: .grouped
                ),
            ],
            slashvibeVersion: "test"
        )
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set(["codex"], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)

        store.setEnabled(true, for: .claudeCode)
        while store.isInFlight(.claudeCode) { await Task.yield() }
        #expect(store.lastFailureText(for: .claudeCode) != nil)
        #expect(store.lastFailureText(for: .codex) == nil)

        store.setEnabled(false, for: .codex)
        while store.isInFlight(.codex) { await Task.yield() }
        #expect(store.lastFailureText(for: .claudeCode) != nil)
        #expect(store.lastFailureText(for: .codex) == nil)
    }

    /// When the CLI is not installed consent still takes effect: no failure copy, the "CLI not installed" hint is in place; it clears
    /// on refresh once the config directory appears. The toggle panel uses this to show the inline gray text "Connects automatically after install".
    @Test
    func cliAbsentHintTracksDiskPresence() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hook-store-consent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let bundledRelay = base.appendingPathComponent("bundled-relay")
        try Data("relay".utf8).write(to: bundledRelay)
        let installer = HookInstaller(
            relayBundledURL: bundledRelay,
            relayDestinationURL: base.appendingPathComponent("hook-relay"),
            manifestURL: base.appendingPathComponent("hook-manifest.json"),
            providers: [
                .init(
                    provider: "claude",
                    configPath: base.appendingPathComponent("absent-claude")
                        .appendingPathComponent("claude-settings.json").path,
                    socketPath: "/tmp/hook-store-consent-claude.sock",
                    managedEvents: HookConfigInstaller.claudeManagedEvents,
                    format: .grouped
                ),
                .init(
                    provider: "codex",
                    configPath: base.appendingPathComponent("codex-hooks.json").path,
                    socketPath: "/tmp/hook-store-consent-codex.sock",
                    managedEvents: HookConfigInstaller.codexManagedEvents,
                    format: .grouped
                ),
            ],
            slashvibeVersion: "test"
        )
        let ephemeral = makeEphemeralDefaults()
        ephemeral.defaults.set(["claude", "codex"], forKey: consentKey)
        let store = HookIntegrationStore(defaults: ephemeral.defaults, installer: installer)

        await store.refreshCLIPresence()
        #expect(store.isCLIAbsent(.claudeCode))
        #expect(!store.isCLIAbsent(.codex))

        // Re-enable the toggle while the CLI is not installed: consent is persisted, no failure copy (distinct from a real install failure).
        store.setEnabled(false, for: .claudeCode)
        while store.isInFlight(.claudeCode) { await Task.yield() }
        store.setEnabled(true, for: .claudeCode)
        while store.isInFlight(.claudeCode) { await Task.yield() }
        #expect(store.isEnabled(.claudeCode))
        #expect(store.lastFailureText(for: .claudeCode) == nil)

        // Config directory appears = CLI installed: the hint clears after refresh.
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent("absent-claude"),
            withIntermediateDirectories: true
        )
        await store.refreshCLIPresence()
        #expect(!store.isCLIAbsent(.claudeCode))
    }
}
