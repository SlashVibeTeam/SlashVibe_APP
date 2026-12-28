import Foundation
import Testing
@testable import SlashVibeInfrastructure

@Suite
struct KeymapScriptRunnerTests {
    @Test
    func shellOutputAndExitStatusAreReported() async {
        #expect(await KeymapScriptRunner.run("echo hello", language: .shell) == .finished(status: 0, output: "hello\n"))
        #expect(await KeymapScriptRunner.run("echo oops >&2; exit 3", language: .shell) == .finished(status: 3, output: "oops\n"))
    }

    @Test
    func longRunningScriptIsStoppedAtTheTimeout() async {
        #expect(await KeymapScriptRunner.run("sleep 5", language: .shell, timeout: .milliseconds(300)) == .timedOut)
    }

    @Test(.bug(id: "keymap-script-cancellation", "Replacing a chain could report an active script as timed out"))
    func replacingAChainLetsItsRunningScriptFinish() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = """
        touch '\(marker.path)'
        while [[ -e '\(marker.path)' ]]; do sleep 0.01; done
        echo completed
        """
        let running = Task { await KeymapScriptRunner.run(script, language: .shell) }
        try #require(await eventuallyHolds("script started") { FileManager.default.fileExists(atPath: marker.path) })
        running.cancel()
        try FileManager.default.removeItem(at: marker)
        #expect(await running.value == .finished(status: 0, output: "completed\n"))
    }

    @Test
    func javascriptRunsThroughOsascript() async {
        #expect(await KeymapScriptRunner.run("1 + 2", language: .javascript) == .finished(status: 0, output: "3\n"))
    }

    @Test
    func logSummaryOfARunCarriesTheExitStatusAndSizeInsteadOfTheOutput() {
        let outcome = KeymapScriptRunner.Outcome.finished(status: 3, output: "PRIVATE-MARKER")

        #expect(outcome.logSummary == "exited 3, 14 output bytes")
    }
}
