import Combine
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure

/// Source of truth for Agent integration consent and switches: one switch per provider; on = the user consents to install (including Codex
/// one-click trust), off = uninstall. The one-time prompt on the home page and the Settings "Agent Connections" page share this store.
///
/// What is persisted is the **consent set** (the desired state); the actual installation on disk is carried out by `HookInstaller`,
/// and the launch reconcile only covers providers inside the consent set.
@MainActor
final class HookIntegrationStore: ObservableObject {
    enum Provider: String, CaseIterable {
        case claudeCode = "claude"
        case codex = "codex"
        case openCode = "opencode"
    }

    @Published private(set) var enabledProviders: Set<String>
    @Published private var changes: [String: Task<Void, Never>] = [:]
    private weak var healthPass: AgentMonitoringActivation?
    /// Codex trust pending (installation already succeeded); nil = trust has no anomaly. Set by a switch install, a trust
    /// retry, and every startup check or patrol that reconciles Codex, so trust it could not write shows too.
    @Published private(set) var codexTrustPendingReason: CodexTrustPendingReason?
    /// User-readable reason for the most recent operation failure, attributed per provider (the inline red text appears only on
    /// its own provider row, with no cross-row crosstalk); a switch operation or a trust retry clears its provider's old text when it starts.
    @Published private(set) var lastFailureTexts: [String: String] = [:]
    /// Error floating window: so people also know when the settings page is not in front of them (clicking connect on the home banner,
    /// a failed or automatically shut off integration from a background health check, a failed trust retry).
    /// While the settings page is showing, the inline text carries it and the floating window does not pop up again. Wired up by AppServices.
    weak var notices: NoticeCenter?
    /// Providers whose CLI is not installed on this machine: consent remains (the switch stays on), and installation is deferred until the CLI is ready.
    /// Changes only with the config directory on disk and is refreshed when the list appears; shown as inline gray text, distinct from the failure red text.
    @Published private(set) var cliAbsentProviders: Set<String> = []
    /// Grok Bot is a read-only source: it only reads its local conversation cache and writes no third-party config, so it does not enter the consent set;
    /// on by default, and can be turned off in settings.
    @Published private(set) var grokBotEnabled: Bool

    private let defaults: UserDefaults
    private let installer: HookInstaller
    private static let enabledProvidersKey = AppPreferenceKeys.HookIntegration.enabledProviders
    private static let grokBotEnabledKey = AppPreferenceKeys.HookIntegration.grokBotEnabled
    /// Callback after each time the consent set is persisted (the monitoring runtime uses it to start/stop the data plane of the corresponding provider).
    /// The initial value does not go through this path — the runtime reads `enabledProviders` directly at startup.
    var onConsentChanged: (@MainActor (Set<String>) -> Void)?

    init(defaults: UserDefaults, installer: HookInstaller) {
        self.defaults = defaults
        self.installer = installer
        self.grokBotEnabled = defaults.object(forKey: Self.grokBotEnabledKey) as? Bool ?? true
        if let stored = defaults.stringArray(forKey: Self.enabledProvidersKey) {
            self.enabledProviders = Set(stored)
        } else if defaults.bool(forKey: OnboardingStateStore.completionStorageKey) {
            // Onboarding is complete but no choice was ever written: these installs already wrote hooks for Claude Code and Codex
            // during the "all on by default" period; keep those two and persist, without uninstalling on the user's behalf; providers that did not exist then (OpenCode) are not turned on on their behalf.
            let legacy = [Provider.claudeCode, .codex].map(\.rawValue)
            self.enabledProviders = Set(legacy)
            defaults.set(legacy.sorted(), forKey: Self.enabledProvidersKey)
        } else {
            // Fresh install: write no third-party config before the user chooses; the home page asks (`needsDecision`).
            self.enabledProviders = []
        }
        self.needsDecision = defaults.stringArray(forKey: Self.enabledProvidersKey) == nil
    }

    /// The user has not yet made a choice about Agent integration (fresh install); the home page asks once on this basis.
    @Published private(set) var needsDecision: Bool

    /// Answer to the home page prompt: Connect = turn on the agents the prompt names, those with `connectedByPrompt` (each installs
    /// on its own); Later = persist an empty choice, and afterwards it is changed only in settings.
    func decide(connect: Bool) {
        needsDecision = false
        if connect {
            for provider in Provider.allCases where provider.connectedByPrompt {
                setEnabled(true, for: provider)
            }
        } else {
            persistConsent()
        }
    }

    func isEnabled(_ provider: Provider) -> Bool {
        enabledProviders.contains(provider.rawValue)
    }

    func isInFlight(_ provider: Provider) -> Bool {
        changes[provider.rawValue] != nil
    }

    func lastFailureText(for provider: Provider) -> String? {
        lastFailureTexts[provider.rawValue]
    }

    func isCLIAbsent(_ provider: Provider) -> Bool {
        cliAbsentProviders.contains(provider.rawValue)
    }

    /// Refresh the "CLI not installed" set when the list appears: the only change source is the config directory on disk
    /// (the user installing / uninstalling a CLI); switch operations do not affect it.
    func refreshCLIPresence() async {
        var absent: Set<String> = []
        for provider in Provider.allCases {
            if !(await installer.cliPresent(named: provider.rawValue)) {
                absent.insert(provider.rawValue)
            }
        }
        cliAbsentProviders = absent
    }

    /// The installer persists one manifest for all providers. Even a different provider's
    /// pending change invalidates the entire scan before any file operation is scheduled.
    private func change(_ provider: Provider, _ operation: @escaping @MainActor () async -> Void) {
        healthPass?.invalidate()
        changes[provider.rawValue] = Task {
            await operation()
            changes[provider.rawValue] = nil
        }
    }

    func settledConsent(for pass: AgentMonitoringActivation) async -> Set<String> {
        while pass.isValid, let change = changes.values.first { await change.value }
        if pass.isValid { healthPass = pass }
        return enabledProviders
    }

    func setEnabled(_ enabled: Bool, for provider: Provider) {
        guard !isInFlight(provider) else { return }
        guard enabled != isEnabled(provider) else { return }
        lastFailureTexts[provider.rawValue] = nil
        resolveNotice(provider)
        change(provider) {
            do {
                if enabled {
                    let outcome = try await self.installer.installProvider(named: provider.rawValue)
                    if provider == .codex {
                        self.codexTrustPendingReason = outcome.trustPendingReason
                        self.logTrustPendingIfAny(outcome.trustPendingReason, trigger: "install")
                    }
                    self.insertConsent(provider.rawValue)
                } else {
                    try await self.installer.uninstallProvider(named: provider.rawValue)
                    if provider == .codex {
                        self.codexTrustPendingReason = nil
                    }
                    self.removeConsent(provider.rawValue)
                }
            } catch {
                // A failed switch bounces back and does not persist consent; the error is presented explicitly (no silently pretending to succeed).
                let text = Self.failureText(for: error)
                self.lastFailureTexts[provider.rawValue] = text
                self.postNotice(provider, level: .error, title: L10n.Notices.Agent.connectFailed(provider.displayName),
                                body: text, detail: String(describing: error))
            }
        }
    }

    /// Presents what a startup check or patrol did, per consented provider. The reason of a failed install goes to the
    /// provider's row, and to one notice each time it changes. A provider back in place or not present loses its failure text and
    /// notice; the Codex trust state goes to the amber row.
    func present(_ results: [String: HookInstaller.ProviderResult]) {
        for (name, result) in results {
            // A switch operation in flight presents its own outcome.
            guard let provider = Provider(rawValue: name), isEnabled(provider), !isInFlight(provider) else { continue }
            if case .failed(let error) = result {
                let text = Self.failureText(for: error)
                guard lastFailureTexts[name] != text else { continue }
                lastFailureTexts[name] = text
                postNotice(provider, level: .warning, title: L10n.Notices.Agent.connectFailed(provider.displayName),
                           body: text, detail: String(describing: error))
                continue
            }
            if lastFailureTexts[name] != nil {
                lastFailureTexts[name] = nil
                resolveNotice(provider)
            }
            guard provider == .codex else { continue }
            switch result {
            case .connected(let trustPending):
                if trustPending != codexTrustPendingReason {
                    logTrustPendingIfAny(trustPending, trigger: "reconcile")
                }
                codexTrustPendingReason = trustPending
            case .notPresent:
                codexTrustPendingReason = nil
            // A round that tried nothing did not try the trust write either.
            case .unchanged, .failed:
                break
            }
        }
    }

    /// Automatic shutoff after the health check repeatedly fails to repair: goes through the same uninstall path to remove consent and managed hooks,
    /// and the inline text explains the reason for the automatic shutoff (distinguished from a manual shutoff). If uninstall fails, consent is not changed — the switch stays
    /// in place, and the check retries the automatic shutoff on the next tick. A configuration file that cannot be read does not
    /// count as such a failure: the shutoff completes and leaves the files as they are.
    func autoDisable(providerNamed name: String) {
        guard let provider = Provider(rawValue: name) else { return }
        guard !isInFlight(provider), isEnabled(provider) else { return }
        // Why the last repair failed (`present(_:)`): the text shown after the shutoff keeps it, so the user knows what to fix.
        let reason = lastFailureTexts[provider.rawValue]
        change(provider) {
            do {
                do {
                    try await self.installer.uninstallProvider(named: provider.rawValue)
                } catch let error as HookInstaller.InstallError {
                    guard case .configUnreadable = error else { throw error }
                    SlashVibeLog.log(
                        "hook health auto-disable left an unreadable file as it is provider=\(provider.rawValue): \(error)",
                        category: .agent,
                        level: .warning
                    )
                }
                if provider == .codex {
                    self.codexTrustPendingReason = nil
                }
                self.removeConsent(provider.rawValue)
                // The reason comes first: the Settings row shows one line, and its switch already shows the agent is off.
                let text = [reason, L10n.AppOnboarding.onboardingAgentAutoDisabled].compactMap { $0 }.joined(separator: "\n")
                self.lastFailureTexts[provider.rawValue] = text
                self.postNotice(provider, level: .warning, title: L10n.Notices.Agent.autoDisabled(provider.displayName),
                                body: text, detail: nil)
            } catch {
                SlashVibeLog.log(
                    "hook health auto-disable uninstall failed: \(error)",
                    category: .agent,
                    level: .warning
                )
            }
        }
    }

    /// Retry when Codex trust is pending: rerun the install path (idempotent) and refresh the amber row with the new trust result.
    func retryCodexTrust() {
        let provider = Provider.codex
        guard !isInFlight(provider) else { return }
        lastFailureTexts[provider.rawValue] = nil
        resolveNotice(provider)
        change(provider) {
            do {
                let outcome = try await self.installer.installProvider(named: provider.rawValue)
                self.codexTrustPendingReason = outcome.trustPendingReason
                self.logTrustPendingIfAny(outcome.trustPendingReason, trigger: "retry")
                self.insertConsent(provider.rawValue)
            } catch {
                let text = Self.failureText(for: error)
                self.lastFailureTexts[provider.rawValue] = text
                self.postNotice(provider, level: .error, title: L10n.Notices.Agent.connectFailed(provider.displayName),
                                body: text, detail: String(describing: error))
                SlashVibeLog.log(
                    "codex trust retry install failed: \(error)",
                    category: .agent,
                    level: .warning
                )
            }
        }
    }

    /// Trust pending is no longer a silent state: the amber row is visible only when the UI is open, so the log lets on-site troubleshooting
    /// (such as a one-click trust failure) avoid relying on file mtime forensics.
    private func logTrustPendingIfAny(_ reason: CodexTrustPendingReason?, trigger: String) {
        guard let reason else { return }
        SlashVibeLog.log(
            "codex hook trust pending after \(trigger): \(reason)",
            category: .agent,
            level: .warning
        )
    }

    private func insertConsent(_ provider: String) {
        enabledProviders.insert(provider)
        persistConsent()
    }

    private func removeConsent(_ provider: String) {
        enabledProviders.remove(provider)
        persistConsent()
    }

    /// Read by the Grok Bot switch; the monitoring runtime starts/stops its data plane incrementally through the same callback.
    func setGrokBotEnabled(_ enabled: Bool) {
        guard grokBotEnabled != enabled else { return }
        grokBotEnabled = enabled
        defaults.set(enabled, forKey: Self.grokBotEnabledKey)
        onConsentChanged?(enabledProviders)
    }

    private func persistConsent() {
        needsDecision = false
        defaults.set(Array(enabledProviders).sorted(), forKey: Self.enabledProvidersKey)
        onConsentChanged?(enabledProviders)
    }

    private func noticeContent(_ provider: Provider, level: NoticeCenter.Level, title: String,
                               body: String, detail: String?) -> NoticeCenter.Content {
        NoticeCenter.Content(
            level: level, icon: .asset("V2Grid"),
            sourceName: L10n.Notices.Agent.kind, sourceKind: L10n.Notices.Agent.kind,
            title: title, body: body, technicalDetail: detail,
            actions: [NoticeCenter.Action(title: L10n.Notices.Action.openSettings, isPrimary: true) {
                AppMenuNavigation.shared.destination = .settings(.software)
            }])
    }

    /// One notice per agent, replaced by a newer one: a failure fixed while the window was hidden must not show up afterwards.
    private func postNotice(_ provider: Provider, level: NoticeCenter.Level, title: String, body: String, detail: String?) {
        // The queue takes no second notice under a key that is not resolved.
        resolveNotice(provider)
        notices?.post(key: Self.noticeKey(provider), page: NoticePage.settings,
                      noticeContent(provider, level: level, title: title, body: body, detail: detail))
    }

    private func resolveNotice(_ provider: Provider) {
        notices?.resolve(Self.noticeKey(provider))
    }

    private static func noticeKey(_ provider: Provider) -> String {
        "agent.\(provider.rawValue)"
    }

    private static func failureText(for error: Error) -> String {
        if let installError = error as? HookInstaller.InstallError {
            switch installError {
            case .unsupportedConfiguration, .concurrentEdit:
                return L10n.AppOnboarding.onboardingAgentConfigConflict
            case .restoreFailed:
                return L10n.AppOnboarding.onboardingAgentRecovery
            case .userDisabledCodexHooks:
                return L10n.AppOnboarding.onboardingAgentCodexHooksDisabled
            case .pluginFileConflict:
                return L10n.AppOnboarding.onboardingAgentOpenCodePluginConflict
            case .configUnreadable(let path, _):
                return L10n.Notices.Agent.configUnreadable((path as NSString).abbreviatingWithTildeInPath)
            case .backupFailed(let path, _):
                return L10n.Notices.Agent.backupFailed((path as NSString).abbreviatingWithTildeInPath)
            case .configUnwritable(let path, _):
                return L10n.Notices.Agent.configUnwritable((path as NSString).abbreviatingWithTildeInPath)
            case .providerNotFound:
                break
            }
        }
        if let trustError = error as? CodexHookTrustWriter.TrustError {
            switch trustError {
            case .codexBinaryMissing, .codexVersionUnparsable, .unsupportedCodexVersion:
                return L10n.AppOnboarding.onboardingAgentCodexTrustPending
            case .hooksJSONUnreadable, .managedGroupNotFound:
                return L10n.AppOnboarding.onboardingAgentErrorGeneric
            }
        }
        if error is ClaudeStatusLineConfig.ConfigError {
            return L10n.Notices.Agent.claudeSettingsInvalid
        }
        return L10n.AppOnboarding.onboardingAgentErrorGeneric
    }
}

extension HookIntegrationStore.Provider {
    /// The agent's name as the user reads it: in notices and on its Settings row.
    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .openCode: "OpenCode"
        }
    }

    /// Whether the home page prompt's Connect turns this agent on. The prompt names Claude Code and Codex; OpenCode is not in the
    /// prompt text and is turned on only from the settings page.
    ///
    /// The switch is exhaustive: an agent added to the consent set says whether the prompt connects it, so the prompt copy and this
    /// stay in step.
    var connectedByPrompt: Bool {
        switch self {
        case .claudeCode, .codex: true
        case .openCode: false
        }
    }
}
