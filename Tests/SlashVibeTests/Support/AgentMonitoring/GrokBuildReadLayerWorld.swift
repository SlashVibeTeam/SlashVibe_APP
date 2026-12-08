import Foundation
import SlashVibeDomain
@testable import SlashVibeInfrastructure

/// Shared assembly of the Grok Build read-layer test world (design/agents/grok-build.md "Discovery", "Record reading"): a temporary
/// `GROK_HOME`, read by the real reachability detector, ingress, tail pool and liveness evidence in the production recipe. The
/// process table is a fake: every pid is gone until a test says otherwise.
///
/// Driving: `tick()` is the engine's 3s `grokbuild.sessions` read, `tickTails()` its `grokbuild.tail` read; a change to the process
/// table starts a new probe round, so the next tick reads it.
final class GrokBuildReadLayerWorld: @unchecked Sendable {

    /// The fixture session of `Tests/Fixtures/AgentMonitor/grok-build/home-1.0/`, held by pid 4242.
    static let fixtureSession = "0199f0a1-7c2e-7000-8000-00000000a001"
    static let fixturePID: Int32 = 4242
    /// The fixture's timeline: the session opened at 09:00:00Z on 2026-11-18, its TUI started 10 seconds before; now is 09:03.
    static let fixtureNow = Date(timeIntervalSince1970: 1_794_992_580)
    static let fixtureLaunch = Date(timeIntervalSince1970: 1_794_992_390)

    let home: URL
    let now: Date
    let processes = ProcessTable()
    let tailPool = FileTailPool()
    let reachability: GrokBuildReachabilityDetector
    let ingress: GrokBuildIngress
    let evidence: MergingEvidenceSource
    private let probeClock: ClockBox
    private let recorder = ClaudeIngressBatchRecorder()
    private let pump: Task<Void, Never>

    /// A world over a copy of the fixture `GROK_HOME`; `anchor` is what the pid of a holder leads to.
    static func fixture(anchor: JumpAnchor? = nil) throws -> GrokBuildReadLayerWorld {
        let home = makeHomeURL()
        try FileManager.default.copyItem(
            at: AgentMonitoringFixturePaths.grokBuildFixturesDir().appendingPathComponent("home-1.0"), to: home)
        return GrokBuildReadLayerWorld(home: home, now: fixtureNow, anchor: anchor)
    }

    /// A world over an empty `GROK_HOME`.
    static func empty(now: Date) throws -> GrokBuildReadLayerWorld {
        let home = makeHomeURL()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return GrokBuildReadLayerWorld(home: home, now: now, anchor: nil)
    }

    private static func makeHomeURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("grok-home-\(UUID().uuidString)")
    }

    private init(home: URL, now: Date, anchor: JumpAnchor?) {
        self.home = home
        self.now = now
        let probeClock = ClockBox(now: now)
        self.probeClock = probeClock
        reachability = GrokBuildReachabilityDetector(
            home: home,
            processLaunchTime: { [processes] pid in processes.query(pid) },
            clock: { probeClock.now }
        )
        ingress = GrokBuildIngress(
            home: home,
            reachability: reachability,
            tailPool: tailPool,
            anchorForPID: { _ in anchor },
            // An explicit 30-day window: the fixture's times are fixed, and the default window differs between builds.
            admission: SessionFreshnessPolicy(recentWindow: 30 * 86_400),
            clock: { now }
        )
        evidence = MergingEvidenceSource(
            targets: { [ingress] in await LivenessProbeTarget.tracked(by: ingress) },
            probe: reachability,
            logLabel: "grokbuild.liveness.test"
        )
        let stream = ingress.batches
        pump = Task { [recorder] in
            for await batch in stream {
                await recorder.record(batch)
            }
        }
    }

    deinit {
        pump.cancel()
    }

    // MARK: - Driving surface

    func activate() async {
        await ingress.activate()
        await evidence.activate()
    }

    /// The engine's 3s `grokbuild.sessions` read: discovery, holding and title.
    func tick() async {
        await ingress.tick()
    }

    /// The engine's 3s `grokbuild.tail` read of every followed `updates.jsonl`.
    func tickTails() {
        tailPool.tick()
    }

    /// Sets what the process table says about `pid`, and starts a new probe round so the next tick reads it.
    func setProcess(_ pid: Int32, _ query: ProcessLaunchTimeQuery) {
        processes.set(pid, query)
        nextProbeRound()
    }

    /// Starts a new probe round: the reachability memo serves a fact for one second, so a test that has changed a file the
    /// detector reads calls this before the round that must read it.
    func nextProbeRound() {
        probeClock.now = probeClock.now.addingTimeInterval(5)
    }

    /// The number of batches that arrived since the last take, without waiting.
    func recordedBatchCount() async -> Int {
        await recorder.all().count
    }

    /// Takes every batch that arrived, without waiting.
    func takeBatches() async -> [[AgentObservation]] {
        await recorder.takeAll()
    }

    /// Waits for the pipeline to settle, then takes every batch that arrived.
    func drainBatches() async -> [[AgentObservation]] {
        await recorder.settle()
        return await recorder.takeAll()
    }

    func teardown() async {
        pump.cancel()
        await evidence.shutdown()
        await ingress.shutdown()
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Files

    var registryURL: URL { home.appendingPathComponent("active_sessions.json") }

    func sessionDirectory(_ sessionID: String, cwd: String) -> URL {
        GrokBuildSessionStore.sessionsRoot(home: home)
            .appendingPathComponent(GrokBuildSessionStore.encodeCwd(cwd) ?? "")
            .appendingPathComponent(sessionID)
    }

    var fixtureUpdatesURL: URL {
        sessionDirectory(Self.fixtureSession, cwd: "/tmp/grok-demo").appendingPathComponent("updates.jsonl")
    }

    /// Writes `active_sessions.json` with one entry per session, each opened a minute before the world's clock.
    func writeRegistry(_ entries: [(sessionID: String, pid: Int32, cwd: String)]) throws {
        let openedAt = now.addingTimeInterval(-60).formatted(.iso8601)
        let rows: [[String: Any]] = entries.map {
            ["session_id": $0.sessionID, "pid": Int($0.pid), "cwd": $0.cwd, "opened_at": openedAt]
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: registryURL)
    }

    /// Writes a session's `summary.json`, active half a minute before the world's clock.
    func writeSummary(_ sessionID: String, cwd: String, title: String) throws {
        let directory = sessionDirectory(sessionID, cwd: cwd)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let summary: [String: Any] = [
            "info": ["id": sessionID, "cwd": cwd],
            "generated_title": title,
            "last_active_at": now.addingTimeInterval(-30).formatted(.iso8601),
        ]
        try JSONSerialization.data(withJSONObject: summary).write(to: directory.appendingPathComponent("summary.json"))
    }

    /// Appends lines to the fixture session's `updates.jsonl`.
    func appendUpdates(_ lines: [String]) throws {
        let handle = try FileHandle(forWritingTo: fixtureUpdatesURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// The process table the detector asks: a pid not set is gone.
    final class ProcessTable: @unchecked Sendable {
        private let lock = NSLock()
        private var queries: [Int32: ProcessLaunchTimeQuery] = [:]

        func set(_ pid: Int32, _ query: ProcessLaunchTimeQuery) {
            lock.lock(); defer { lock.unlock() }
            queries[pid] = query
        }

        func query(_ pid: Int32) -> ProcessLaunchTimeQuery {
            lock.lock(); defer { lock.unlock() }
            return queries[pid] ?? .gone
        }
    }
}

extension GrokBuildReadLayerWorld: IngressWorld {

    private static let gateCwd = "/tmp/grok-gate"
    private static let gatePIDs: [Int32] = [501, 502]

    /// A world with one session registered and its TUI not running.
    static func gateWorld() async throws -> GrokBuildReadLayerWorld {
        let world = try empty(now: IngressWorlds.now)
        try world.writeRegistry([(IngressWorlds.firstSessionID, gatePIDs[0], gateCwd)])
        try world.writeSummary(IngressWorlds.firstSessionID, cwd: gateCwd, title: "first")
        await world.activate()
        return world
    }

    /// A TUI that holds a session is the agent program (design/agents/grok-build.md "Discovery").
    func setAgentProgramRunning(_ running: Bool) async {
        for pid in Self.gatePIDs {
            setProcess(pid, running ? .alive(now.addingTimeInterval(-120)) : .gone)
        }
    }

    func addSecondSession() async throws {
        try writeRegistry([
            (IngressWorlds.firstSessionID, Self.gatePIDs[0], Self.gateCwd),
            (IngressWorlds.secondSessionID, Self.gatePIDs[1], Self.gateCwd),
        ])
        try writeSummary(IngressWorlds.secondSessionID, cwd: Self.gateCwd, title: "second")
    }

    func reconcile() async {
        await tick()
    }

    func trackedSessionIDs() async -> Set<String> {
        Set(await ingress.trackedActivities().map(\.sessionID.productSessionID))
    }
}
