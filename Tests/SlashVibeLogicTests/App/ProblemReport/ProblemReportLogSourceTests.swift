import Foundation
import os
import SlashVibeDeviceProtocols
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let environment = ProblemReportEnvironment(
    appVersion: "1.2.3", appBuild: "45", osVersion: "14.5.0", firmwareVersion: nil)

private func entry(
    _ message: String, secondsAgo: TimeInterval = 60, process: String = "SlashVibe"
) -> ProblemReportLogEntry {
    ProblemReportLogEntry(
        date: now.addingTimeInterval(-secondsAgo), level: "notice", category: "voice", process: process,
        processID: 7, message: message)
}

private func source(
    collectingSince: Date = .distantPast,
    saved: @escaping @Sendable (Date) throws -> [ProblemReportLogEntry],
    currentRun: @escaping @Sendable (Date) throws -> [ProblemReportLogEntry] = { _ in [] }
) -> SystemProblemReportLogSource {
    SystemProblemReportLogSource(
        processNames: ["SlashVibe", "slashvibe-device-runtime"], collectingSince: collectingSince,
        homeDirectory: "/Users/example", now: { now }, readSavedLog: saved, readCurrentRun: currentRun)
}

/// Unpacks a gzip file with the Compression framework and checks its trailer, independently of the writer.
private func gunzip(_ gzip: Data) throws -> Data {
    let bytes = [UInt8](gzip)
    try #require(bytes.count > 18 && Array(bytes[0..<4]) == [0x1f, 0x8b, 0x08, 0x00])
    let content = try (Data(bytes[10..<(bytes.count - 8)]) as NSData).decompressed(using: .zlib) as Data
    func trailer(_ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
    }
    #expect(trailer(bytes.count - 8) == CRC32.checksum(content))
    #expect(trailer(bytes.count - 4) == UInt32(content.count))
    return content
}

@Suite("Problem report log")
struct ProblemReportLogSourceTests {
    @Test
    func previewTextIsByteForByteWhatTheGzipHolds() async throws {
        let log = try await source(saved: { _ in
            [entry("saved /Users/example/a for someone@example.com", secondsAgo: 120), entry("first\nsecond")]
        }).snapshot(environment)

        #expect(try gunzip(log.gzip) == Data(log.text.utf8))
        #expect(log.scope == .last24Hours)
        #expect(log.text == """
            SlashVibe problem report log
            app: 1.2.3 (45)
            macOS: 14.5.0
            firmware: unknown
            scope: last_24h
            first entry: 2027-01-15T07:58:00.000Z
            last entry: 2027-01-15T07:59:00.000Z
            dropped oldest entries: 0

            2027-01-15T07:58:00.000Z notice voice SlashVibe[7] saved ~/a for <email>
            2027-01-15T07:59:00.000Z notice voice SlashVibe[7] first\\nsecond

            """)
    }

    @Test
    func readsOnlyThisAppsProcessesFromTheLaterOfADayAgoAndTheCollectionStart() async throws {
        let read: @Sendable (Date) throws -> [ProblemReportLogEntry] = { _ in
            [
                entry("two days old", secondsAgo: 48 * 3600),
                entry("before the start", secondsAgo: 3600),
                entry("app", secondsAgo: 30),
                entry("device helper", secondsAgo: 20, process: "slashvibe-device-runtime"),
                entry("test runner", secondsAgo: 10, process: "xctest"),
            ]
        }

        let sinceStart = try await source(collectingSince: now.addingTimeInterval(-600), saved: read)
            .snapshot(environment)
        let sinceADayAgo = try await source(saved: read).snapshot(environment)

        #expect(sinceStart.text.contains("] app\n") && sinceStart.text.contains("] device helper\n"))
        #expect(!sinceStart.text.contains("before the start") && !sinceStart.text.contains("test runner"))
        #expect(sinceADayAgo.text.contains("before the start") && !sinceADayAgo.text.contains("two days old"))
    }

    @Test
    func anUnreadableSavedLogLeavesTheCurrentRunAndSaysWhy() async throws {
        let log = try await source(
            saved: { _ in throw NSError(domain: "LogDomain", code: 9) },
            currentRun: { _ in [entry("still here")] }
        ).snapshot(environment)

        #expect(log.scope == .currentRun)
        #expect(log.text.contains("scope: current_run\n"))
        #expect(log.text.contains("fallback reason: LogDomain 9\n"))
        #expect(log.text.contains("still here"))
    }

    @Test
    func noReadableLogStillGivesTheHeaderWithBothReasons() async throws {
        let log = try await source(
            saved: { _ in throw NSError(domain: "LogDomain", code: 9) },
            currentRun: { _ in throw NSError(domain: "LogDomain", code: 10) }
        ).snapshot(environment)

        #expect(log.scope == .unavailable)
        #expect(log.text.contains("first entry: none\n"))
        #expect(log.text.hasSuffix("fallback reason: LogDomain 9; LogDomain 10\n\n"))
        #expect(try gunzip(log.gzip) == Data(log.text.utf8))
    }

    @Test
    func anEmptySavedLogGivesWayToTheCurrentRunAndSaysWhy() async throws {
        let log = try await source(saved: { _ in [] }, currentRun: { _ in [entry("only in this run")] })
            .snapshot(environment)

        #expect(log.scope == .currentRun)
        #expect(log.text.contains("scope: current_run\n"))
        #expect(log.text.contains("fallback reason: saved log is empty\n"))
        #expect(log.text.contains("only in this run"))
    }

    @Test
    func aDayWithNothingLoggedAnywhereIsReportedAsItIs() async throws {
        let log = try await source(saved: { _ in [] }).snapshot(environment)

        #expect(log.scope == .last24Hours)
        #expect(log.text.contains("first entry: none\n"))
        #expect(!log.text.contains("fallback reason"))
    }

    @Test
    func cancellingTheCallerStopsTheReadingItself() async throws {
        let started = OSAllocatedUnfairLock(initialState: false)
        let log = source(saved: { _ in
            started.withLock { $0 = true }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            // wait-exempt: stands in for a long synchronous read that only its own task's cancellation ends
            while !Task.isCancelled, ContinuousClock.now < deadline { usleep(10_000) }
            try Task.checkCancellation()
            return [entry("read to the end")]
        })

        let reading = Task { try await log.snapshot(environment) }
        try #require(await eventuallyHolds { started.withLock { $0 } })
        reading.cancel()

        await #expect(throws: CancellationError.self) { try await reading.value }
    }

    @Test
    func anOversizedLogLosesItsOldestEntriesAndSaysHowMany() async throws {
        let filler = String(repeating: "x", count: 1000)
        let log = try await source(saved: { _ in
            (0..<5000).map { entry("n=\($0) \(filler)", secondsAgo: TimeInterval(5000 - $0)) }
        }).snapshot(environment)

        let lines = log.text.split(separator: "\n").filter { $0.contains(" n=") }
        #expect(log.text.utf8.count <= ProblemReportLogDocument.textByteLimit)
        #expect(log.text.utf8.count > ProblemReportLogDocument.textByteLimit - 2000)
        #expect(log.text.contains("dropped oldest entries: \(5000 - lines.count)\n"))
        #expect(lines.first?.contains(" n=\(5000 - lines.count) ") == true)
        #expect(lines.last?.contains(" n=4999 ") == true)
    }

    @Test
    func aLogThatCompressesPoorlyIsCutUntilTheGzipFits() async throws {
        let log = try await source(saved: { _ in
            var generator = SystemRandomNumberGenerator()
            return (0..<3000).map { index in
                let noise = (0..<32).map { _ in String(generator.next() as UInt64, radix: 36) }.joined()
                return entry("n=\(index) \(noise)", secondsAgo: TimeInterval(3000 - index))
            }
        }).snapshot(environment)

        #expect(log.gzip.count <= ProblemReportLogDocument.gzipByteLimit)
        #expect(log.gzip.count > ProblemReportLogDocument.gzipByteLimit - 4096)
        #expect(log.text.contains(" n=2999 ") && !log.text.contains(" n=0 "))
        #expect(!log.text.contains("dropped oldest entries: 0\n"))
        #expect(try gunzip(log.gzip) == Data(log.text.utf8))
    }

    @Test
    func cancellingTheReadThrowsInsteadOfFallingBack() async {
        let log = source(saved: { _ in throw CancellationError() }, currentRun: { _ in [entry("other")] })

        await #expect(throws: CancellationError.self) { try await log.snapshot(environment) }
    }
}
