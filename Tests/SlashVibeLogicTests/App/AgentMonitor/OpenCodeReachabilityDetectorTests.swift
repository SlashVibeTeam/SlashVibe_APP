import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// `OpenCodeReachabilityDetector`: the process facts of one round, probed once per round (design/mechanisms.md "Process probes"),
/// and OpenCode's channel probe (design/agents/opencode.md "Perception").
@Suite struct OpenCodeReachabilityDetectorTests {

    private final class ServiceProbe: @unchecked Sendable {
        var output: String? = ""
        let runs = ProbeCounter()

        var detector: OpenCodeServiceDetector {
            OpenCodeServiceDetector(runExecutable: { [runs, output] _, _ in
                runs.increment()
                return output
            })
        }
    }

    private let clock = ClockBox()

    private func makeDetector(dirs: OpenCodeReadLayerHarness.FixtureDirs, service: ServiceProbe) -> OpenCodeReachabilityDetector {
        OpenCodeReachabilityDetector(
            viewers: OpenCodeViewerRegistry(
                directoryURL: dirs.viewersDir,
                launchTime: OpenCodeReadLayerHarness.launchTimeFake()
            ),
            appRunning: MutableAppRunning(false),
            serviceDetector: service.detector,
            clock: { [clock] in clock.now }
        )
    }

    /// The record `writeViewerRecord` writes for pid 101.
    private static let parkedTUI = OpenCodeViewerRecord(
        pid: 101, startedAt: OpenCodeReadLayerHarness.baseMS, sessionID: nil, tty: "/dev/ttys000",
        termProgram: "iTerm.app", termSessionId: nil, tmuxPane: nil, updatedAt: OpenCodeReadLayerHarness.baseMS)

    @Test
    func readersOfOneRoundShareOneProbe() async throws {
        let service = ServiceProbe()
        service.output = "4242\n"
        let detector = makeDetector(dirs: try OpenCodeReadLayerHarness.makeDirs(), service: service)

        let first = await detector.snapshot()
        let second = await detector.snapshot()

        #expect(first == OpenCodeReachabilityDetector.Snapshot(serviceRunning: true, viewers: .read([]), guiHost: nil))
        #expect(second == first)
        #expect(service.runs.value == 1)
    }

    @Test
    func nextRoundProbesAgainAndReadsTheNewViewerRecord() async throws {
        let dirs = try OpenCodeReadLayerHarness.makeDirs()
        let service = ServiceProbe()
        let detector = makeDetector(dirs: dirs, service: service)
        _ = await detector.snapshot()

        try OpenCodeReadLayerHarness.writeViewerRecord(dirs: dirs, pid: 101, sessionID: nil, updatedAtMS: OpenCodeReadLayerHarness.baseMS)
        #expect(await detector.snapshot().viewers == .read([]))

        clock.now = clock.now.addingTimeInterval(ReachabilityMemo<Int>.roundTTL + 1)
        #expect(await detector.snapshot().viewers == .read([Self.parkedTUI]))
        #expect(service.runs.value == 2)
    }

    @Test
    func agentProgramRunsWhileATUIIsLiveWhateverTheServiceDoes() async throws {
        let dirs = try OpenCodeReadLayerHarness.makeDirs()
        let service = ServiceProbe()
        service.output = nil
        let detector = makeDetector(dirs: dirs, service: service)
        #expect(await detector.snapshot().agentProgramRunning == false)

        try OpenCodeReadLayerHarness.writeViewerRecord(dirs: dirs, pid: 101, sessionID: nil, updatedAtMS: OpenCodeReadLayerHarness.baseMS)
        clock.now = clock.now.addingTimeInterval(ReachabilityMemo<Int>.roundTTL + 1)

        let snapshot = await detector.snapshot()
        #expect(snapshot.agentProgramRunning == true)
        #expect(snapshot.serviceRunning == false)
    }

    // MARK: - Channel probe

    private let sessionA = SessionID(product: .openCode, productSessionID: "ses-a")
    private let sessionB = SessionID(product: .openCode, productSessionID: "ses-b")

    private enum ViewersDirectory {
        case present, missing, unreadable
    }

    /// The verdicts of one round for the two sessions, over real viewer records and a fixed service fact.
    private func verdicts(
        viewers: [(pid: Int32, sessionID: String?, updatedAtMS: Double)],
        serviceRunning: Bool,
        serviceOutput: String? = "4242\n",
        processCommandLine: String? = nil,
        directory: ViewersDirectory = .present,
        desktopAppRunning: Bool = false,
        startedAtMS: [Int32: Double] = [:]
    ) async throws -> [MergedLiveness] {
        let dirs = try OpenCodeReadLayerHarness.makeDirs()
        for viewer in viewers {
            try OpenCodeReadLayerHarness.writeViewerRecord(
                dirs: dirs, pid: viewer.pid, sessionID: viewer.sessionID, updatedAtMS: viewer.updatedAtMS,
                startedAtMS: startedAtMS[viewer.pid] ?? OpenCodeReadLayerHarness.baseMS)
        }
        if directory == .missing {
            try FileManager.default.removeItem(at: dirs.viewersDir)
        }
        // A directory that is there and cannot be listed; the permissions come back so the fixture can be removed.
        if directory == .unreadable {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dirs.viewersDir.path)
        }
        defer {
            if directory == .unreadable {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirs.viewersDir.path)
            }
        }
        var pgrep: ProcessToolRunner.Executor = { _, _ in serviceOutput }
        if let processCommandLine { pgrep = Self.pgrep(over: processCommandLine) }
        let detector = OpenCodeReachabilityDetector(
            viewers: OpenCodeViewerRegistry(
                directoryURL: dirs.viewersDir,
                launchTime: OpenCodeReadLayerHarness.launchTimeFake()
            ),
            appRunning: MutableAppRunning(desktopAppRunning),
            serviceDetector: OpenCodeServiceDetector(runExecutable: pgrep)
        )
        let targets = [sessionA, sessionB].map { LivenessProbeTarget(sessionID: $0, recordURL: nil) }
        return await detector.probe(targets).map(\.liveness)
    }

    /// Answers as `pgrep -f` does on a machine whose only process has this command line: the pattern in the arguments is an
    /// extended regular expression searched in it.
    private static func pgrep(over commandLine: String) -> ProcessToolRunner.Executor {
        { _, arguments in
            guard arguments.count == 2, arguments[0] == "-f",
                  let pattern = try? NSRegularExpression(pattern: arguments[1])
            else { return nil }
            let range = NSRange(commandLine.startIndex..., in: commandLine)
            return pattern.firstMatch(in: commandLine, range: range) == nil ? "" : "4242\n"
        }
    }

    private func tuiHold(pid: Int32) -> MergedLiveness {
        .alive(
            AgentProcessIdentity(
                pid: pid, launchTime: Date(timeIntervalSince1970: OpenCodeReadLayerHarness.baseMS / 1_000), kind: .cliWindow),
            reliability: .bestEffort)
    }

    enum TerminalEvidence: Sendable, CaseIterable {
        case noTUI, liveTUI, unreadableDirectory
    }

    @Test(arguments: TerminalEvidence.allCases)
    func openDesktopAppHoldsEverySessionWhateverTheTerminalsSay(_ terminals: TerminalEvidence) async throws {
        let results = try await verdicts(
            viewers: terminals == .liveTUI ? [(pid: 101, sessionID: "ses-a", updatedAtMS: 1_783_000_999_000)] : [],
            serviceRunning: true,
            directory: terminals == .unreadableDirectory ? .unreadable : .present,
            desktopAppRunning: true)

        // `MutableAppRunning` runs the app as pid 1000.
        let appHold = MergedLiveness.alive(
            AgentProcessIdentity(pid: 1000, launchTime: nil, kind: .guiApp), reliability: .authoritative)
        #expect(results == [appHold, appHold])
    }

    enum TerminalPages: Sendable, CaseIterable {
        case homePage, oneOnEachSession, twoOnOneSession
    }

    @Test(arguments: TerminalPages.allCases)
    func aSessionIsHeldOnlyByATUIShowingIt(_ pages: TerminalPages) async throws {
        let viewers: [(pid: Int32, sessionID: String?, updatedAtMS: Double)]
        var startedAtMS: [Int32: Double] = [:]
        let expected: [MergedLiveness]
        switch pages {
        case .homePage:
            viewers = [(pid: 201, sessionID: nil, updatedAtMS: 1_783_000_999_000)]
            expected = [.absent(.bestEffort), .absent(.bestEffort)]
        case .oneOnEachSession:
            // The home page TUI switched most recently and still holds neither.
            viewers = [
                (pid: 201, sessionID: nil, updatedAtMS: 1_783_000_999_000),
                (pid: 202, sessionID: "ses-a", updatedAtMS: 1_783_000_940_000),
                (pid: 203, sessionID: "ses-b", updatedAtMS: 1_783_000_900_000),
            ]
            expected = [tuiHold(pid: 202), tuiHold(pid: 203)]
        case .twoOnOneSession:
            // The one that started first is the identity, although the other has the lower pid and switched later.
            viewers = [
                (pid: 201, sessionID: "ses-a", updatedAtMS: 1_783_000_999_000),
                (pid: 202, sessionID: "ses-a", updatedAtMS: 1_783_000_940_000),
            ]
            // The later start stays within the registry's start-time tolerance, so both records read as live.
            startedAtMS = [201: OpenCodeReadLayerHarness.baseMS + 1_000]
            expected = [tuiHold(pid: 202), .absent(.bestEffort)]
        }

        let results = try await verdicts(viewers: viewers, serviceRunning: true, startedAtMS: startedAtMS)

        #expect(results == expected)
    }

    @Test(arguments: [
        "opencode serve --service",
        "/Applications/OpenCode.app/Contents/Resources/opencode-cli serve --service",
    ])
    func terminalKeepsItsSessionWhicheverBinaryStartedTheService(_ commandLine: String) async throws {
        let results = try await verdicts(
            viewers: [(pid: 101, sessionID: "ses-a", updatedAtMS: 1_783_000_999_000)], serviceRunning: true,
            processCommandLine: commandLine)

        #expect(results == [tuiHold(pid: 101), .absent(.bestEffort)])
    }

    @Test(arguments: ["opencode", "opencode run hi", "opencode-cli --prompt x"])
    func sessionsAreGoneWhenOnlyAnOpenCodeClientRuns(_ commandLine: String) async throws {
        let results = try await verdicts(
            viewers: [(pid: 101, sessionID: nil, updatedAtMS: 1_783_000_999_000)], serviceRunning: false,
            processCommandLine: commandLine)

        #expect(results == [.absent(.authoritative), .absent(.authoritative)])
    }

    enum ServiceState: Sendable, CaseIterable {
        /// Service running and no TUI: weak-evidence absence.
        case serviceWithoutTUI
        /// Service absent: every session is authoritatively absent, whatever the holding records say.
        case serviceDown
        /// Service absent with the desktop app open: the app holds nothing without the executor of its turns.
        case serviceDownWithDesktopApp
        /// The service probe gives no answer: it reads as not running.
        case serviceProbeFailed
    }

    @Test(arguments: ServiceState.allCases)
    func absenceReliabilityFollowsTheServiceState(_ state: ServiceState) async throws {
        let results: [MergedLiveness]
        switch state {
        case .serviceWithoutTUI:
            results = try await verdicts(viewers: [], serviceRunning: true, serviceOutput: "4242\n")
        case .serviceDown, .serviceDownWithDesktopApp:
            results = try await verdicts(
                viewers: [(pid: 101, sessionID: "ses-a", updatedAtMS: 1_783_000_999_000)],
                serviceRunning: false, serviceOutput: "",
                desktopAppRunning: state == .serviceDownWithDesktopApp)
        case .serviceProbeFailed:
            results = try await verdicts(viewers: [], serviceRunning: false, serviceOutput: nil)
        }

        let expected: MergedLiveness = state == .serviceWithoutTUI ? .absent(.bestEffort) : .absent(.authoritative)
        #expect(results == [expected, expected])
    }

    @Test
    func missingViewersDirectoryHoldsNothing() async throws {
        // The TUI plugin has not written its directory: no TUI, so every session is absent(bestEffort) while the service runs
        // (design/agents/opencode.md "Perception").
        let results = try await verdicts(viewers: [], serviceRunning: true, directory: .missing)

        #expect(results == [.absent(.bestEffort), .absent(.bestEffort)])
    }

    @Test
    func unreadableViewersDirectoryLeavesTheChannelSilent() async throws {
        // A directory that is there and cannot be listed: the channel is silent, so no session is declared ended while it cannot be seen.
        let results = try await verdicts(viewers: [], serviceRunning: true, directory: .unreadable)

        #expect(results == [.frozen, .frozen])
    }
}
