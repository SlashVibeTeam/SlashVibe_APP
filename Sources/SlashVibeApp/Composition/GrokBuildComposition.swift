import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

/// Grok Build's registration (design/agents/grok-build.md): the live-session registry, the session directories and the liveness
/// evidence as one plane of the monitoring runtime. Live frames go through the shared hook lane (`AgentProduct.hookLane`). Grok
/// Build has no quota source, no viewed signal and no token usage.
@MainActor
enum GrokBuildComposition {

    static func makeRegistration(_ context: AgentRegistrationContext) -> AgentRegistration {
        let home = AgentMonitorPaths.grokBuildHomeURL()
        // The detector owns the facts of a round: the registry and the process of each entry. Discovery, the gates and the
        // evidence read it.
        let reachability = GrokBuildReachabilityDetector(home: home)
        let tailPool = FileTailPool()
        // The anchor at discovery comes from the holding pid: its tty and the terminal above it in the process tree, the parts
        // Claude's and Codex's inferred anchors use.
        let windowDetector = CodexCLIWindowDetector()
        let ingress = GrokBuildIngress(
            home: home,
            reachability: reachability,
            tailPool: tailPool,
            anchorForPID: { [windowDetector] pid in
                CodexCLIWindowDetector.reconstructJumpAnchor(
                    host: windowDetector.resolveHost(for: pid),
                    tty: ClaudeTerminalAnchorResolver.ttyDevice(pid: pid)
                )
            }
        )
        let evidence = MergingEvidenceSource(
            targets: { [ingress] in await LivenessProbeTarget.tracked(by: ingress) },
            probe: reachability,
            logLabel: "grokbuild.liveness"
        )
        let scanner = SessionLivenessScanner(
            evidence: evidence.evidence,
            emit: { [coordinator = context.coordinator] updates in
                await coordinator.ingest(updates)
            }
        )
        let reads = [
            AgentResidentRead(id: "grokbuild.sessions", interval: 3) { await ingress.tick() },
            AgentResidentRead(id: "grokbuild.tail", interval: 3) { tailPool.tick() },
            AgentResidentRead(id: "grokbuild.liveness", interval: 3) { await evidence.probeOnce() },
            AgentResidentRead(id: "grokbuild.sessions.stale-evict", interval: 10) {
                await ingress.evictStaleSessions(now: Date())
            },
        ]

        let plane = ProviderDataPlane(
            provider: HookIntegrationStore.Provider.grokBuild.rawValue,
            product: .grokBuild,
            persistedIngress: ingress,
            manifestSources: [],
            viewedSources: [],
            evidenceOwner: evidence,
            scanner: scanner,
            attachConsumers: { [coordinator = context.coordinator, ingress] in
                await coordinator.attach(ingress)
            },
            activateExtras: {},
            deactivateExtras: {},
            shutdownExtras: {}
        )
        return AgentRegistration(
            product: .grokBuild,
            plane: plane,
            residentReads: reads,
            agentProgramRunning: { [reachability] forceRefresh in
                await reachability.snapshot(forceRefresh: forceRefresh).agentProgramRunning
            },
            quotaSource: nil,
            usageProvider: nil
        )
    }
}
