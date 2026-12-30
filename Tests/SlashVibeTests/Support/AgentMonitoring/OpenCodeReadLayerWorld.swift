import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeInfrastructure

/// Shared assembly of the OpenCode read-layer test world (design/read-layer.md "Unified read layer"): a `session_v2` temp database,
/// TUI holder records, a desktop app switch and a running service, through the real index owner, viewer registry and ingress.
/// Driving: `refresh()` is the engine's 3s `opencode.viewers` tick; `drainBatches()` takes every batch that arrived.
final class OpenCodeReadLayerWorld: @unchecked Sendable {

    typealias SessionFixture = (id: String, idleMSAgo: Double?, archived: Bool)
    typealias ViewerFixture = (pid: Int32, sessionID: String?, updatedAtMSAgo: Double, termProgram: String)

    /// Fixed clock of the world; session activity times are relative to it.
    let now: Date
    let dirs: OpenCodeReadLayerHarness.FixtureDirs
    let index: OpenCodeSessionIndexOwner
    let viewers: OpenCodeViewerRegistry
    /// The desktop app; `setDesktopApp` flips it.
    private let app: MutableAppRunning
    /// OpenCode's reachability probe: the viewer records, the desktop app and the service of one round
    /// (design/mechanisms.md "Process probes").
    let reachability: OpenCodeReachabilityDetector
    let ingress: OpenCodeSessionIngress
    /// The reachability probe's clock. `setViewer` and `setDesktopApp` move it past the memo, so the next round reads the new fact.
    let probeClock: ClockBox
    private let recorder: ClaudeIngressBatchRecorder
    private let pump: Task<Void, Never>

    static func make(
        now: Date = IngressWorlds.now,
        sessions: [SessionFixture] = [],
        viewers: [ViewerFixture] = [],
        desktopAppRunning: Bool = false,
        monitoringStartedMSAgo: Double = 0,
        logOutcome: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) async throws -> OpenCodeReadLayerWorld {
        let dirs = try OpenCodeReadLayerHarness.makeDirs()
        try OpenCodeReadLayerHarness.makeDatabase(dirs: dirs)
        for session in sessions {
            try insert(session, dirs: dirs, now: now)
        }
        for viewer in viewers {
            try write(viewer, dirs: dirs, now: now)
        }
        let index = OpenCodeSessionIndexOwner(databaseURL: dirs.databaseURL)
        let viewerRegistry = OpenCodeViewerRegistry(
            directoryURL: dirs.viewersDir,
            launchTime: OpenCodeReadLayerHarness.launchTimeFake()
        )
        let probeClock = ClockBox()
        let app = MutableAppRunning(desktopAppRunning)
        let reachability = OpenCodeReachabilityDetector(
            viewers: viewerRegistry,
            appRunning: app,
            serviceDetector: OpenCodeServiceDetector(runExecutable: { _, _ in "4242\n" }),
            clock: { [probeClock] in probeClock.now }
        )
        let ingress = OpenCodeSessionIngress(index: index, reachability: reachability, logOutcome: logOutcome)
        // The batch consumer starts first; the manifest source cold-starts afterwards.
        let recorder = ClaudeIngressBatchRecorder()
        let stream = ingress.batches
        let pump = Task {
            for await batch in stream {
                await recorder.record(batch)
            }
        }
        await ingress.activate(now: now.addingTimeInterval(-monitoringStartedMSAgo / 1_000))
        await index.activate()
        return OpenCodeReadLayerWorld(
            now: now,
            dirs: dirs,
            index: index,
            viewers: viewerRegistry,
            app: app,
            reachability: reachability,
            ingress: ingress,
            probeClock: probeClock,
            recorder: recorder,
            pump: pump
        )
    }

    private init(
        now: Date,
        dirs: OpenCodeReadLayerHarness.FixtureDirs,
        index: OpenCodeSessionIndexOwner,
        viewers: OpenCodeViewerRegistry,
        app: MutableAppRunning,
        reachability: OpenCodeReachabilityDetector,
        ingress: OpenCodeSessionIngress,
        probeClock: ClockBox,
        recorder: ClaudeIngressBatchRecorder,
        pump: Task<Void, Never>
    ) {
        self.now = now
        self.dirs = dirs
        self.index = index
        self.viewers = viewers
        self.app = app
        self.reachability = reachability
        self.ingress = ingress
        self.probeClock = probeClock
        self.recorder = recorder
        self.pump = pump
    }

    // MARK: - Driving surface

    /// The engine's 3s `opencode.viewers` tick: discovery from the manifest and anchor re-issue.
    func refresh() async {
        await ingress.refresh(now: now)
    }

    /// The engine's 10s over-age eviction.
    func evictStale(at now: Date) async {
        await ingress.evictStaleSessions(now: now)
    }

    /// Waits for the pipeline to settle, then takes all observation batches.
    func drainBatches() async -> [[AgentObservation]] {
        await recorder.settle()
        return await recorder.takeAll()
    }

    func teardown() async {
        pump.cancel()
        await ingress.shutdown()
        await index.shutdown()
    }

    // MARK: - Fixtures

    /// Adds a session row whose activity is `idleMSAgo` before the world clock.
    func insertSession(_ session: SessionFixture) throws {
        try Self.insert(session, dirs: dirs, now: now)
    }

    /// Writes a session's last turn, its times before the world clock. An end before the start belongs to the turn before it.
    func setTurn(_ id: String, startedMSAgo: Double?, endedMSAgo: Double?, outcome: String?) throws {
        let nowMS = now.timeIntervalSince1970 * 1_000
        try OpenCodeReadLayerHarness.setTurn(
            dirs: dirs, id: id, busyMS: startedMSAgo.map { nowMS - $0 }, idleMS: endedMSAgo.map { nowMS - $0 }, outcome: outcome
        )
    }

    func dropColumn(_ name: String) throws {
        try OpenCodeReadLayerHarness.dropColumn(dirs: dirs, name: name)
    }

    func deleteSession(_ id: String) throws {
        try OpenCodeReadLayerHarness.deleteSession(dirs: dirs, id: id)
    }

    /// Writes the TUI holder record; nil removes every record, so no TUI is live. The next round reads the new record.
    func setViewer(_ viewer: ViewerFixture?) throws {
        try Self.write(viewer, dirs: dirs, now: now)
        expireProbeMemo()
    }

    /// Opens or closes the desktop app. The next round reads the new state.
    func setDesktopApp(running: Bool) {
        app.running = running
        expireProbeMemo()
    }

    private func expireProbeMemo() {
        probeClock.now = probeClock.now.addingTimeInterval(5)
    }

    private static func insert(_ session: SessionFixture, dirs: OpenCodeReadLayerHarness.FixtureDirs, now: Date) throws {
        try OpenCodeReadLayerHarness.insertSession(
            dirs: dirs,
            id: session.id,
            title: "Title \(session.id)",
            directory: "/tmp/\(session.id)",
            idleMS: session.idleMSAgo.map { now.timeIntervalSince1970 * 1_000 - $0 },
            archivedMS: session.archived ? now.timeIntervalSince1970 * 1_000 : nil
        )
    }

    private static func write(_ viewer: ViewerFixture?, dirs: OpenCodeReadLayerHarness.FixtureDirs, now: Date) throws {
        guard let viewer else {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dirs.viewersDir.path)) ?? []
            for name in names where name.hasSuffix(".json") && !name.hasSuffix(".cmd.json") {
                try? FileManager.default.removeItem(at: dirs.viewersDir.appendingPathComponent(name))
            }
            return
        }
        try OpenCodeReadLayerHarness.writeViewerRecord(
            dirs: dirs,
            pid: viewer.pid,
            sessionID: viewer.sessionID,
            updatedAtMS: now.timeIntervalSince1970 * 1_000 - viewer.updatedAtMSAgo,
            termProgram: viewer.termProgram
        )
    }
}

extension OpenCodeReadLayerWorld: IngressWorld {

    /// The cross-ingress scenarios test the shared gate, so the agent program is the desktop app, which reaches every session.
    /// A terminal reaches only the session it shows; that condition is in `OpenCodeSessionIngressTests`.
    func setAgentProgramRunning(_ running: Bool) async {
        setDesktopApp(running: running)
    }

    func addSecondSession() async throws {
        try insertSession((id: IngressWorlds.secondSessionID, idleMSAgo: 10_000, archived: false))
    }

    func reconcile() async {
        // The index delivers its entries to the ingress over a stream, and the discovery tick reads what landed, so let it land.
        await ingress.reconcile()
        try? await Task.sleep(for: .milliseconds(100))
        await refresh()
    }

    func trackedSessionIDs() async -> Set<String> {
        await ingress.trackedSessionIDs()
    }
}
