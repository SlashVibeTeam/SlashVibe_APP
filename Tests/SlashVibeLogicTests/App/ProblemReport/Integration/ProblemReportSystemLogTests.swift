import Foundation
import os
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// Writes to the real system log and reads back this test process's own entries alone.
@Suite("Problem report system log")
struct ProblemReportSystemLogTests {
    @Test(.bug(id: "problem-report-earlier-build-lines",
               "Lines an earlier build logged with user content between two launches were sent with the report"))
    func onlyTheLineWrittenUnderThisBuildsSubsystemIsReported() async throws {
        let marker = UUID().uuidString
        let started = Date()
        let environment = ProblemReportEnvironment(
            appVersion: "1.2.3", appBuild: "45", osVersion: "14.5.0", firmwareVersion: nil)
        let source = SystemProblemReportLogSource(
            processNames: [ProcessInfo.processInfo.processName], homeDirectory: "/Users/example", now: { Date() },
            readSavedLog: { _ in throw NSError(domain: "LogDomain", code: 9) },
            // Reading takes seconds per day of system log, whatever the process holds, so it starts at this test.
            readCurrentRun: { _ in try SystemProblemReportLogSource.readCurrentRunLog(started) })

        // The line to leave out is written first, so it is in the log once the later one is.
        Logger(subsystem: "ai.slashvibe.desktop", category: LogCategory.problemReport.rawValue)
            .notice("earlier build \(marker, privacy: .public)")
        SlashVibeLog.log("this build \(marker)", category: .problemReport, level: .notice)

        try #require(await eventuallyHolds("the report holds the line this build wrote", timeout: .seconds(30)) {
            let log = try? await source.snapshot(environment)
            return log?.text.contains("this build \(marker)") == true
        })
        let log = try await source.snapshot(environment)
        #expect(log.text.contains("this build \(marker)"))
        #expect(!log.text.contains("earlier build \(marker)"))
    }
}
