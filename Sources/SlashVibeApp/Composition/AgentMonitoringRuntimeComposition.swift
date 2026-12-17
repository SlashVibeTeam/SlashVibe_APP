@MainActor
enum AgentMonitoringRuntimeComposition {
    static func make(_ monitor: AgentMonitorComposition.Result) -> AgentMonitoringRuntime {
        // Provider data plane component bundle: the monitoring switch (consent) starts and stops each bundle as a whole.
        let agentMonitoring = AgentMonitoringRuntime(
            monitorCoordinator: monitor.coordinator,
            hookInstaller: monitor.hookInstaller,
            hookIntegration: monitor.hookIntegration,
            agentReadTickEngine: monitor.readTickEngine,
            tokenWidgetRuntime: monitor.tokenWidgetRuntime,
            planes: monitor.registrations.map(\.plane),
            monitorIngress: monitor.ingress,
            monitorTransport: monitor.transport,
            sessionTokenUsageTracker: monitor.sessionTokenUsageTracker,
            agentQuotaCoordinator: monitor.quotaCoordinator,
            completionAdapter: monitor.completionAdapter
        )
        // Consent changes (settings switch / patrol auto-off) → that provider's data plane is turned on/off incrementally.
        monitor.hookIntegration.onConsentChanged = { [agentMonitoring] _ in
            Task { await agentMonitoring.applyConsent() }
        }
        // The hook health patrol hangs on the unified read layer's tick engine (60s tier): the healthy beat is a pure file read, and only drift goes through
        // self-heal; the engine starts and stops with runtime start/suspend, so patrol and monitoring lifecycle share one phase.
        monitor.readTickEngine.register(id: "hooks.health", interval: 60) { [agentMonitoring] in
            await agentMonitoring.runHookHealthPass()
        }
        return agentMonitoring
    }
}
