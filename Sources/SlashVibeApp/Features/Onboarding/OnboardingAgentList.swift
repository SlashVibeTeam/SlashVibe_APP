import SlashVibeDomain
import SwiftUI

/// The agents page under the header: the heading, a centred lineup with one column per `AgentProduct`, and the message
/// area. A column is one button, switched as `AgentProduct.connection` says. It reads and writes the store directly;
/// the store is observed here because AppServices does not forward its changes.
struct OnboardingAgentList: View {
    @ObservedObject var store: HookIntegrationStore
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: AgentProduct?
    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    /// Six columns fill the content width; fewer agents stand centred instead of stretching.
    private var columnWidth: CGFloat { (OnboardingCanvasLayout.size.width - n(128)) / 6 }

    /// At most six to a row, the rows as even as they can be.
    private var rows: [[AgentProduct]] {
        let agents = AgentProduct.allCases
        let rowCount = (agents.count + 5) / 6
        let perRow = (agents.count + rowCount - 1) / rowCount
        return stride(from: 0, to: agents.count, by: perRow).map { Array(agents[$0..<min($0 + perRow, agents.count)]) }
    }

    var body: some View {
        // The page reads its copy here, so a language switch has to redraw it.
        let _ = interfaceLocale
        let lineup = rows
        let single = lineup.count == 1
        // More than one row trades icon size and air for height, so that twelve agents fit without scrolling.
        VStack(spacing: 0) {
            Text(L10n.AppOnboarding.onboardingAgentTitle)
                .font(Typography.onboarding(size: 48, weight: .medium))
                .frame(height: n(50))
            Text(L10n.AppOnboarding.onboardingAgentSubtitle)
                .font(Typography.onboarding(size: 24, weight: .light))
                .frame(height: n(27))
                .padding(.top, n(11))
            VStack(spacing: n(40)) {
                ForEach(lineup, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(row, id: \.self) { product in column(product, large: single) }
                    }
                }
            }
            .padding(.top, n(single ? 95 : 56))
            // Fixed below the lineup and given the rest of the height: nothing above it moves when a line appears.
            messages
                .multilineTextAlignment(.center)
                .frame(maxWidth: n(1012))
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, n(single ? 109 : 56))
        }
        .padding(.top, n(single ? 110 : 79))
        .task { await store.refreshCLIPresence() }
        // The onboarding page is black even when the app appearance is light. `Theme.Colors` are dynamic NSColors
        // that follow the view's color scheme, so the page pins it to dark.
        .environment(\.colorScheme, .dark)
    }

    private func column(_ product: AgentProduct, large: Bool) -> some View {
        let selected = isOn(product)
        // Point sizes of this page, not rescaled from the 1440 design.
        let size: CGFloat = large ? 114 : 76
        return Button { toggle(product) } label: {
            VStack(spacing: 0) {
                AgentIcon(product: product, size: size)
                    .saturation(selected ? 1 : 0)
                    // Grey alone leaves the coloured art far darker than the white glyphs; the lift levels them.
                    .brightness(selected ? 0 : 0.4)
                    // A hovered icon must not outshine the selected one (the lifted grey is brighter than most art), so
                    // that a click brightens or holds it instead of dimming it on release.
                    .opacity(selected ? 1 : (hovered == product ? 0.55 : 0.42))
                indicator(product, width: size)
                    .padding(.top, n(large ? 29 : 20))
                Text(product.displayName)
                    .font(Typography.onboarding(size: large ? 28 : 22.5, weight: .medium))
                    .foregroundStyle(selected ? Color(hex: 0xE8EEF1) : .white.opacity(0.6))
                    .lineLimit(1)
                    .frame(height: n(27))
                    .padding(.top, n(18))
            }
            .frame(width: columnWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.svPress)
        .svFocusRing(cornerRadius: Theme.Radius.card)
        .onHover { inside in
            if inside { hovered = product } else if hovered == product { hovered = nil }
        }
        .accessibilityRepresentation {
            Toggle(product.displayName, isOn: Binding(get: { selected }, set: { _ in toggle(product) }))
                .disabled(isInFlight(product))
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: selected)
        .animation(reduceMotion ? nil : .linear(duration: 0.1), value: hovered)
    }

    /// The line under an icon. A switch still in flight after a moment puts a spinner in its place without taking more
    /// room; until then the line stays.
    private func indicator(_ product: AgentProduct, width: CGFloat) -> some View {
        var color = isOn(product) ? Theme.Colors.logoAccent : Color(hex: 0x2E2E2E)
        var glow = isOn(product) ? Theme.Colors.logoAccent.opacity(0.55) : .clear
        if case .hooks(let provider) = product.connection {
            if store.lastFailureText(for: provider) != nil {
                (color, glow) = (Theme.Colors.error, .clear)
            } else if awaitsTrust(provider) {
                (color, glow) = (Theme.Colors.waitOrange, .clear)
            }
        }
        let motion: Animation? = reduceMotion ? nil : .easeOut(duration: 0.2)
        return SVDelayedBusy(isBusy: isInFlight(product)) { showsBusy in
            Capsule().fill(color)
                .frame(width: width, height: 3)
                .shadow(color: glow, radius: 7)
                .opacity(showsBusy ? 0 : 1)
                .overlay { if showsBusy { SVBusyIndicator().transition(.opacity) } }
                .animation(motion, value: showsBusy)
                .animation(motion, value: color)
        }
    }

    private func isOn(_ product: AgentProduct) -> Bool {
        switch product.connection {
        case .hooks(let provider): store.isEnabled(provider)
        case .readOnly: store.grokBotEnabled
        }
    }

    private func isInFlight(_ product: AgentProduct) -> Bool {
        guard case .hooks(let provider) = product.connection else { return false }
        return store.isInFlight(provider)
    }

    private func toggle(_ product: AgentProduct) {
        switch product.connection {
        case .hooks(let provider): store.setEnabled(!store.isEnabled(provider), for: provider)
        case .readOnly: store.setGrokBotEnabled(!store.grokBotEnabled)
        }
    }

    private func awaitsTrust(_ provider: HookIntegrationStore.Provider) -> Bool {
        provider == .codex && store.codexTrustPendingReason != nil
    }

    /// The hooks notice, or one line per agent with something to say. A failure or a pending trust takes the
    /// notice's place. The other lines are remarks: when the room runs short, the notice goes before them, and
    /// they go before a failure or a pending trust.
    private var messages: some View {
        let needsAction = AgentProduct.allCases.contains { product in
            guard case .hooks(let provider) = product.connection else { return false }
            return store.lastFailureText(for: provider) != nil || awaitsTrust(provider)
        }
        return ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                if !needsAction {
                    messageText(L10n.AppOnboarding.onboardingAgentHooksNotice, color: .white.opacity(0.6))
                }
                lines(remarks: true)
            }
            lines(remarks: !needsAction)
        }
    }

    private func lines(remarks: Bool) -> some View {
        VStack(spacing: 0) {
            ForEach(AgentProduct.allCases, id: \.self) { product in message(for: product, remarks: remarks) }
        }
    }

    /// The first that applies: the last failure, Codex's pending trust, a CLI still to be installed.
    @ViewBuilder
    private func message(for product: AgentProduct, remarks: Bool) -> some View {
        switch product.connection {
        case .hooks(let provider):
            if let failure = store.lastFailureText(for: provider) {
                messageText(L10n.AppOnboarding.onboardingAgentMessage(
                    L10n.Notices.Agent.connectFailed(product.displayName), failure), color: Theme.Colors.error)
            } else if awaitsTrust(provider) {
                HStack(alignment: .firstTextBaseline, spacing: n(12)) {
                    messageText(L10n.AppOnboarding.onboardingAgentCodexTrustPending, color: Theme.Colors.waitOrange)
                    Button(L10n.AppOnboarding.onboardingAgentCodexTrustRetry) { store.retryCodexTrust() }
                        .font(Typography.onboarding(size: 18, weight: .medium))
                        .buttonStyle(.svText)
                        .fixedSize()
                }
            } else if remarks, store.isEnabled(provider), store.isCLIAbsent(provider) {
                messageText(L10n.AppOnboarding.onboardingAgentCliAbsent(product.displayName),
                            color: Theme.Colors.textMuted)
            }
        case .readOnly:
            if remarks, store.grokBotEnabled {
                messageText(L10n.AppOnboarding.onboardingAgentMessage(
                    product.displayName, L10n.AppOnboarding.onboardingAgentReadOnly), color: Theme.Colors.textMuted)
            }
        }
    }

    /// Three lines: a reason may take two, and the text after an automatic shutoff adds a line of its own.
    private func messageText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(Typography.onboarding(size: 18, weight: .light))
            .foregroundStyle(color)
            .lineLimit(3)
    }
}
