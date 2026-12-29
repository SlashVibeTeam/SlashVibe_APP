import AppKit
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SlashVibeInfrastructure
import SwiftUI

/// Settings › Agent connections: one row per agent, in `AgentProduct` order, as `AgentProduct.connection` says
/// (design/data-plane.md "Where an agent is registered"). Each row leads with the icon the device draws for that agent.
struct AgentConnectionsCard: View {
    @EnvironmentObject private var appServices: AppServices
    /// Observed here, not read through `appServices`: AppServices does not forward this store's changes, so a row that only
    /// reads it through the environment object keeps drawing the old switch until something else redraws it.
    @ObservedObject var store: HookIntegrationStore

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            SVSettingsGroupLabel(AppCopy.agentsGroup)
            SVSettingsCard {
                ForEach(AgentProduct.allCases, id: \.self) { product in
                    Group { rows(for: product) }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// The rows of one agent. An agent that connects through hooks has its switch row, and Codex's trust notice follows its row.
    @ViewBuilder
    private func rows(for product: AgentProduct) -> some View {
        switch product.connection {
        case .hooks(let provider):
            hooksRow(for: provider, product: product)
            if provider == .codex { codexTrustNotice }
        case .readOnly:
            grokBotToggleRow
        }
    }

    /// The switch row of an agent that connects through hooks: on = install hooks (take over events such as approval/questions),
    /// off = uninstall. To the left of the switch the row shows one thing: the spinner once a change has been in flight for a
    /// moment, else the reason of the last failure, whether the switch is on or off, else the session status of an agent that is
    /// on. Appearing or disappearing does not change the row height.
    private func hooksRow(for provider: HookIntegrationStore.Provider, product: AgentProduct) -> some View {
        SVSettingsRow(title: provider.displayName) {
            AgentIcon(product: product)
        } trailing: {
            SVDelayedBusy(isBusy: store.isInFlight(provider)) { showsBusy in
                if showsBusy {
                    ProgressView().controlSize(.small)
                } else if let failure = store.lastFailureText(for: provider) {
                    // One line truncated with hover to see the full text: two lines would stretch this row.
                    Text(failure).font(Typography.caption()).foregroundStyle(Theme.Colors.error)
                        .lineLimit(1).truncationMode(.tail).help(failure)
                } else if store.isEnabled(provider) {
                    AgentSessionStatusWord(screen: appServices.screenPresentation, product: product)
                }
            }
            SVSwitch(isOn: Binding(get: { store.isEnabled(provider) }, set: { store.setEnabled($0, for: provider) }),
                     label: provider.displayName)
        }
    }

    /// Grok Bot: reads only the local conversation cache, installs no hook, and the switch takes effect immediately.
    private var grokBotToggleRow: some View {
        SVSettingsRow(title: "Grok Bot") {
            AgentIcon(product: .grokBot)
        } trailing: {
            if store.grokBotEnabled {
                AgentSessionStatusWord(screen: appServices.screenPresentation, product: .grokBot)
            }
            SVSwitch(isOn: Binding(get: { store.grokBotEnabled }, set: { store.setGrokBotEnabled($0) }),
                     label: "Grok Bot")
        }
    }

    /// Codex trust pending: amber notice + retry (copy shared with the onboarding page). It is not a row of the card: it
    /// stays with the Codex row above it, and the card's next line falls below it.
    @ViewBuilder
    private var codexTrustNotice: some View {
        if store.codexTrustPendingReason != nil {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(Typography.caption())
                    .foregroundStyle(Theme.Colors.waitOrange)
                Text(L10n.AppOnboarding.onboardingAgentCodexTrustPending)
                    .font(Typography.caption())
                    .foregroundStyle(Theme.Colors.waitOrange)
                Spacer(minLength: 8)
                SVSmallButton(title: L10n.AppOnboarding.onboardingAgentCodexTrustRetry) {
                    store.retryCodexTrust()
                }
            }
            .padding(.vertical, Theme.Spacing.md)
        }
    }
}

/// Status word to the left of each Agent connection row's switch (final wording): the device dashboard has sessions of that Agent → "Connected · N sessions", otherwise → "Not detected".
/// It cannot be read before the dashboard snapshot is generated; no status word is written, and "Not detected" is not used as a stand-in.
private struct AgentSessionStatusWord: View {
    @ObservedObject var screen: ScreenPresentationModel
    let product: AgentProduct

    var body: some View {
        if let cards = screen.displayState.snapshot?.taskBoard?.cards {
            let count = cards.count { $0.agentProduct == product }
            Text(count > 0 ? AppCopy.agentConnected(count) : AppCopy.agentNotDetected)
                .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted).lineLimit(1)
        }
    }
}
