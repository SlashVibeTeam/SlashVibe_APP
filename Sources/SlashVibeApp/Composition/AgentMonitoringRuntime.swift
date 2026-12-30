import Foundation
import SlashVibeDeviceProtocols
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

/// Monitoring data-plane component bundle for a single provider: the consent switch starts and stops each bundle as a whole —
/// off = stop reading sources, collect existing session cards, stop that provider's dedicated IPC / quota parts (that
/// agent is not monitored); consumer wiring (`attachConsumers`) is independent of consent and is also prepared in the off state
/// (consumer first, then producer, so a stream flows as soon as it is turned on).
struct ProviderDataPlane {
    let provider: String
    let product: AgentProduct
    let persistedIngress: any PersistedSessionOwner
    let manifestSources: [any SessionManifestSourceOwner]
    let evidenceOwner: any LivenessEvidenceOwner
    let scanner: SessionLivenessScanner
    let attachConsumers: @Sendable () async -> Void
    let activateExtras: @Sendable () async -> Void
    let deactivateExtras: @Sendable () async -> Void
    let shutdownExtras: @Sendable () async -> Void
    /// Read-only source (Grok Bot): has no hook and does not enter the consent set; its own switch decides start and stop; nil = follow the consent set.
    var readOnlySwitch: (@MainActor () -> Bool)? = nil

    @MainActor
    func isEnabled(consented: Set<String>) -> Bool {
        readOnlySwitch?() ?? consented.contains(provider)
    }
}

/// Start/stop orchestration of the Agent monitoring pipeline: the launch gate starts it, suspends and resumes it while the onboarding
/// guide is run again, and ends it at exit.
///
/// Lifecycle invariant: `start()` / `resume` must first prepare the downstream consumer / coordinator, then start the
/// upstream producer; `suspend()` / `shutdown()` do the reverse, stopping the producer first, then the downstream.
/// Data already in the event stream must be drained gracefully and not dropped because of a pause; otherwise Infrastructure's
/// read cursor would run ahead of the Application Registry. The diagnostics stream only consumes the event stream and stays resident across suspend.
///
/// The provider data plane starts and stops by consent (monitoring switch = that agent's master monitoring switch):
/// `start()` activates only the consented planes; consent changes at runtime are applied incrementally
/// through `applyConsent`; on close, existing session cards of that provider are collected with synthesized ended.
@MainActor
final class AgentMonitoringRuntime {
    let monitorCoordinator: AgentMonitorCoordinator
    let hookInstaller: HookInstaller
    private let hookIntegration: HookIntegrationStore
    private let planes: [ProviderDataPlane]
    private let agentReadTickEngine: AgentReadTickEngine
    private let tokenWidgetRuntime: TokenWidgetRuntimeCoordinator
    private let monitorIngress: AgentMonitorBridgeIngress
    private let monitorTransport: HookTransport
    private let sessionTokenUsageTracker: SessionTokenUsageTracker
    private let agentQuotaCoordinator: AgentQuotaCoordinator
    private let completionAdapter: CompletionNotificationAdapter
    private let diagnosticSetup: Task<[Task<Void, Never>], Never>

    private var screenInputTask: Task<Void, Never>?

    func observeScreen(_ screen: ScreenCoordinator) {
        precondition(screenInputTask == nil && !isTerminated)
        screenInputTask = Self.consume(screen.inputAvailability) { [monitorIngress] available in
            await monitorIngress.setScreenInputAvailable(available)
        }
    }

    deinit { screenInputTask?.cancel() }

    private var isStarted = false
    private var isTerminated = false
    private var lifecycleGeneration: UInt64 = 0
    /// The same activation guards the worker, its queued evidence and the registry commit.
    private var activePlanes: [String: AgentMonitoringActivation] = [:]
    private var consumersReady = false
    private var consentTask: Task<Void, Never>?
    private var pendingRevocations: Set<String> = []
    private var consentPending = false
    /// Activation self-heal cooldown: didBecomeActive can fire frequently, and the healthy path probes
    /// `codex --version` every time (spawning a process), so it must not run unthrottled.
    private var lastActivationHookReconcileAt = Date.distantPast
    private static let activationHookReconcileCooldown: TimeInterval = 300
    /// Failure count for hook health patrol self-heal: accumulated within a threshold, and the switch is turned off automatically on reaching it (pure decision in
    /// `HookHealthScanStrikes`; the threshold is 2 — a single failed beat may be transient jitter, and two consecutive failures establish the verdict).
    private var hookHealthStrikes = HookHealthScanStrikes()
    private var hookHealthPass: AgentMonitoringActivation?

    init(
        monitorCoordinator: AgentMonitorCoordinator,
        hookInstaller: HookInstaller,
        hookIntegration: HookIntegrationStore,
        agentReadTickEngine: AgentReadTickEngine,
        tokenWidgetRuntime: TokenWidgetRuntimeCoordinator,
        planes: [ProviderDataPlane],
        monitorIngress: AgentMonitorBridgeIngress,
        monitorTransport: HookTransport,
        sessionTokenUsageTracker: SessionTokenUsageTracker,
        agentQuotaCoordinator: AgentQuotaCoordinator,
        completionAdapter: CompletionNotificationAdapter
    ) {
        self.monitorCoordinator = monitorCoordinator
        self.hookInstaller = hookInstaller
        self.hookIntegration = hookIntegration
        self.agentReadTickEngine = agentReadTickEngine
        self.tokenWidgetRuntime = tokenWidgetRuntime
        precondition(
            Set(planes.map(\.provider)).count == planes.count,
            "duplicate provider id in monitoring planes"
        )
        precondition(
            Set(planes.map(\.product)).count == planes.count,
            "duplicate product in monitoring planes"
        )
        self.planes = planes
        self.monitorIngress = monitorIngress
        self.monitorTransport = monitorTransport
        self.sessionTokenUsageTracker = sessionTokenUsageTracker
        self.agentQuotaCoordinator = agentQuotaCoordinator
        self.completionAdapter = completionAdapter

        diagnosticSetup = Task {
            await Self.startDiagnosticConsumers(
                completions: completionAdapter, ingress: monitorIngress, coordinator: monitorCoordinator
            )
        }
    }

    func start() async {
        guard !isStarted, !isTerminated else { return }
        isStarted = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration

        // The completion feed has no replay. Register before activating producers, including on a fast launch.
        _ = await diagnosticSetup.value
        guard await continueOrSuspend(generation) else { return }

        await runHookHealthPass(startup: true)
        guard await continueOrSuspend(generation) else { return }

        // Consent lands on the tracker before activate: deviations from switches changed during suspend are
        // aligned here, and later manifest consumption filters by the new set.
        await sessionTokenUsageTracker.applyConsent(hookIntegration.enabledProviders)
        await sessionTokenUsageTracker.activate()
        await agentQuotaCoordinator.activate()

        // Provider data plane: consumer wiring is unconditional (prepared even in the off state), and the producer starts
        // only the consented providers according to consent.
        for plane in planes {
            guard await continueOrSuspend(generation) else { return }
            await plane.attachConsumers()
        }
        guard await continueOrSuspend(generation) else { return }
        consumersReady = true
        consentChanged()
        await consentTask?.value

        // The tick engine starts after all owners and drives tail reads and TTL reconciliation.
        guard await continueOrSuspend(generation) else { return }
        agentReadTickEngine.activate()
        // First inject the coordinator (weak reference), then subscribe to transport frames, and finally start the socket listener.
        guard await continueOrSuspend(generation) else { return }
        await monitorIngress.attach(monitorCoordinator)
        guard await continueOrSuspend(generation) else { return }
        await monitorIngress.attach(monitorTransport)
        guard await continueOrSuspend(generation) else { return }
        await monitorTransport.activate()

        guard await continueOrSuspend(generation) else { return }
    }

    /// Gate deactivation: stop all external activity but keep the reusable event stream and coordinator.
    func suspend() async {
        guard isStarted else { return }
        isStarted = false
        hookHealthPass?.invalidate()
        hookHealthPass = nil
        lifecycleGeneration &+= 1
        consumersReady = false
        for activation in activePlanes.values { activation.invalidate() }
        await consentTask?.value

        // Reverse shutdown: the per-provider data planes stop as a whole (producer → manifest source → ingress consumption,
        // mirroring startup; planes that were not activated are skipped), then stop the shared engine and transport.
        for plane in planes.reversed() {
            await deactivatePlane(plane)
        }
        await agentReadTickEngine.deactivate()
        await monitorTransport.deactivate()
        let removedRouteIDs = await monitorIngress.deactivate()

        // The writeback coordinator has cleared its handles; degrade pending writeBack to sourceOnly to avoid, after re-login,
        // the drift of "button still visible but submit necessarily routeUnavailable".
        await monitorCoordinator.invalidateRoutes(removedRouteIDs)
    }

    /// Process exit path: permanently ends the outward event streams. Reactivation must not call this method again.
    func shutdown() async {
        await suspend()
        isTerminated = true
        screenInputTask?.cancel()
        await screenInputTask?.value
        screenInputTask = nil
        // First finish all producer streams, then reclaim their long-lived consumers. Otherwise
        // an AsyncStream consumer may wait on a stream that never ends during terminal stop.
        for plane in planes {
            await shutdownPlane(plane)
        }
        await agentReadTickEngine.shutdown()
        await monitorTransport.shutdown()
        // Producer has finished: the for-await of the consumers below can wind down deterministically.
        await agentQuotaCoordinator.shutdown()
        await monitorIngress.shutdown()
        await monitorCoordinator.shutdown()
        await completionAdapter.shutdown()
        for consumer in await diagnosticSetup.value { await consumer.value }
        await sessionTokenUsageTracker.shutdown()
    }

    // MARK: - provider data plane (consent-driven)

    /// Invalidate synchronously in the settings callback. A rapid off/on must still close old routes and
    /// drain the old plane before restarting. Only one task reconciles the latest requested switches.
    func consentChanged() {
        guard !isTerminated else { return }
        let consented = hookIntegration.enabledProviders
        hookHealthStrikes.retain(consented)
        for plane in planes where !plane.isEnabled(consented: consented) {
            activePlanes[plane.provider]?.invalidate()
            pendingRevocations.insert(plane.provider)
        }
        consentPending = true
        guard consumersReady, consentTask == nil else { return }
        consentTask = Task {
            defer { consentTask = nil }
            while consumersReady, consentPending {
                consentPending = false
                await applyConsent()
            }
        }
    }

    private func applyConsent() async {
        let revoked = pendingRevocations
        pendingRevocations.removeAll()
        let consented = hookIntegration.enabledProviders.subtracting(revoked)
        await tokenWidgetRuntime.applyConsent(Self.widgetProviders(consented))
        await sessionTokenUsageTracker.applyConsent(consented)
        for plane in planes where revoked.contains(plane.provider) {
            await deactivatePlane(plane)
            await monitorCoordinator.revokeMonitoring(for: plane.product)
        }
        guard consumersReady else { return }
        if !revoked.isDisjoint(with: hookIntegration.enabledProviders) {
            consentPending = true
        }
        guard !consentPending else { return }
        for plane in planes {
            guard consumersReady, !consentPending else { return }
            if plane.isEnabled(consented: consented) {
                await activatePlane(plane)
            }
        }
        guard consumersReady, !consentPending else { return }
        await tokenWidgetRuntime.refresh(forceRefresh: true)
    }

    /// One persisted line per reported user input request (`AgentUserInputIntakeEvent`); a hook and a transcript can both
    /// report the same one.
    nonisolated static func intakeLine(_ event: AgentUserInputIntakeEvent) -> String {
        let outcome: String = switch event.disposition {
        case .applied: "applied"
        case .ignored(let reason): "ignored(\(reason))"
        // The case name only: the payload repeats the untruncated identifiers.
        case .rejected(let reason): "rejected(\(String(describing: reason).prefix { $0 != "(" }))"
        }
        var line = "userInput.requested session=\(event.sessionID.product)/\(String(event.sessionID.productSessionID.prefix(12)))"
            + " turn=\(String(event.turnKey.prefix(12))) request=\(String(event.requestKey.prefix(24)))"
            + " kind=\(event.kind) source=\(event.source) capability=\(event.requestedCapability) outcome=\(outcome)"
        if let question = event.question {
            line += " held=\(question.capability) shape=[\(question.shape.joined(separator: ","))]"
                + " screen=\(question.screenHandoffReason.map { "openOnMac(\($0))" } ?? "answerable")"
        }
        return line
    }

    private static func widgetProviders(_ consented: Set<String>) -> Set<TokenWidgetProvider> {
        Set(consented.compactMap(TokenWidgetProvider.init(rawValue:)))
    }

    /// Activation order mirrors suspend: ingress (producer) → scanner → manifest source → evidence
    /// owner → provider-specific extras (IPC lane, quota source).
    private func activatePlane(_ plane: ProviderDataPlane) async {
        guard activePlanes[plane.provider] == nil else { return }
        let activation = AgentMonitoringActivation()
        activePlanes[plane.provider] = activation
        await monitorCoordinator.beginMonitoring(plane.product, activation: activation)
        guard activation.isValid else { return }
        await plane.persistedIngress.activate()
        guard activation.isValid else { return }
        await plane.scanner.activate()
        for source in plane.manifestSources {
            guard activation.isValid else { return }
            await source.activate()
        }
        guard activation.isValid else { return }
        await plane.evidenceOwner.activate(activation)
        guard activation.isValid else { return }
        await plane.activateExtras()
    }

    private func deactivatePlane(_ plane: ProviderDataPlane) async {
        guard let activation = activePlanes.removeValue(forKey: plane.provider) else { return }
        activation.invalidate()
        await monitorIngress.resetPairing(for: plane.product)
        await plane.deactivateExtras()
        await plane.evidenceOwner.deactivate()
        for source in plane.manifestSources {
            await source.deactivate()
        }
        await plane.scanner.deactivate()
        await plane.persistedIngress.deactivate()
    }

    private func shutdownPlane(_ plane: ProviderDataPlane) async {
        await plane.shutdownExtras()
        await plane.evidenceOwner.shutdown()
        await plane.scanner.shutdown()
        for source in plane.manifestSources {
            await source.shutdown()
        }
        await plane.persistedIngress.shutdown()
    }

    /// A request only reserves work on the source. No external read can delay another provider or hook reconciliation.
    func probeLivenessNow() async {
        guard isStarted, !isTerminated else { return }
        for plane in planes where activePlanes[plane.provider]?.isValid == true {
            await plane.evidenceOwner.probeOnce()
        }
    }

    // MARK: - hook health patrol

    /// Consent-driven hook self-heal on app activation (didBecomeActive): third-party tools may rewrite a
    /// provider's config at any time (wiping the managed group wholesale; inserting before the group index also invalidates
    /// already-written trust entries), so an app that stays resident for days cannot wait for the next launch to repair.
    /// Shares the same idempotent chain as the tick patrol, with cooldown throttling.
    func reconcileHooksOnActivation() async {
        guard isStarted, !isTerminated else { return }
        let now = Date()
        guard now.timeIntervalSince(lastActivationHookReconcileAt) >= Self.activationHookReconcileCooldown else {
            return
        }
        lastActivationHookReconcileAt = now

        await runHookHealthPass()
    }

    /// A switch invalidates the whole manifest. Coalesce ticks during the change and
    /// retry once with settled consent, including when an uninstall rolls back.
    func runHookHealthPass(startup: Bool = false) async {
        guard isStarted, !isTerminated, startup || consumersReady, hookHealthPass == nil else { return }
        let generation = lifecycleGeneration
        defer { if lifecycleGeneration == generation { hookHealthPass = nil } }
        while canContinue(generation) {
            let pass = AgentMonitoringActivation()
            hookHealthPass = pass
            let consented = await hookIntegration.settledConsent(for: pass)
            guard canContinue(generation) else { return }
            guard pass.isValid else { continue }
            guard !consented.isEmpty else {
                hookHealthStrikes.removeAll()
                return
            }
            let maintenance = await hookInstaller.maintainHooks(
                consentedProviders: consented, startup: startup, during: pass
            )
            guard canContinue(generation) else { return }
            guard pass.isValid, let maintenance else { continue }
            hookIntegration.present(maintenance.providers)
            if !startup {
                for provider in hookHealthStrikes.recordUnhealthy(providers: maintenance.unhealthy) {
                    hookIntegration.autoDisable(providerNamed: provider)
                    SlashVibeLog.log("hook health requested auto-disable provider=\(provider)", category: .agent, level: .warning)
                }
            }
            return
        }
    }

    private func canContinue(_ generation: UInt64) -> Bool {
        !Task.isCancelled && isStarted && !isTerminated && lifecycleGeneration == generation
    }

    /// When a start is deactivated during an await, immediately take the same compensating deactivation path so that side effects of the already-completed
    /// attach/activate do not linger into the next activation.
    private func continueOrSuspend(_ generation: UInt64) async -> Bool {
        guard canContinue(generation) else {
            if lifecycleGeneration == generation { await suspend() }
            return false
        }
        return true
    }

    /// One reader per stream for the runtime's lifetime, including time spent suspended.
    private nonisolated static func startDiagnosticConsumers(
        completions: CompletionNotificationAdapter,
        ingress: AgentMonitorBridgeIngress,
        coordinator: AgentMonitorCoordinator
    ) async -> [Task<Void, Never>] {
        // Consume completion deltas only. Full snapshots can contain the entire transcript.
        let completion = consume(await completions.makeEventsStream()) { event in
            switch event {
            case .upsert(let presence):
                let turnID = presence.currentMainTurn?.id.turnKey ?? "nil"
                SlashVibeLog.log(
                    "completion.upsert session=\(presence.id.product) turn=\(String(turnID.prefix(12)))",
                    category: .agent,
                    level: .debug
                )
            case .remove(let turnID):
                SlashVibeLog.log(
                    "completion.remove turn=\(String(turnID.turnKey.prefix(12)))",
                    category: .agent,
                    level: .debug
                )
            }
        }
        // Only the frame identity and reason may reach the log.
        let rejection = consume(await ingress.rejections) { rejection in
            SlashVibeLog.log(
                "ingress.rejected frame=\(String(rejection.frameID.prefix(8))) reason=\(rejection.logReason)",
                category: .agent,
                level: .warning
            )
        }
        let yields = consume(await ingress.yieldEvents) { event in
            SlashVibeLog.log(
                "hookLane.yielded session=\(event.sessionID.product)/\(String(event.sessionID.productSessionID.prefix(12))) surface=\(event.surface) requests=\(event.requestKeys.map { String($0.prefix(20)) })",
                category: .agent,
                level: .info
            )
        }
        // Persist request shape and identity without question or option text.
        let intake = consume(await coordinator.intakeEvents) { event in
            SlashVibeLog.log(Self.intakeLine(event), category: .agent, level: .notice)
        }
        let writeback = consume(await coordinator.writebackEvents) { event in
            let level: LogLevel = (event.stage == .submitted) ? .debug : .warning
            SlashVibeLog.log(
                "writeback.\(event.stage) kind=\(event.kind) request=\(String(event.requestKey.prefix(20)))",
                category: .agent,
                level: level
            )
        }
        return [completion, rejection, yields, intake, writeback]
    }

    private nonisolated static func consume<Event: Sendable>(
        _ stream: AsyncStream<Event>, record: @escaping @Sendable (Event) async -> Void
    ) -> Task<Void, Never> {
        Task {
            for await event in stream { await record(event) }
        }
    }
}
