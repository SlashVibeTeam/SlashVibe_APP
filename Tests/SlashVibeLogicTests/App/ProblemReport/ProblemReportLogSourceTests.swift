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
    _ message: String, secondsAgo: TimeInterval = 60, process: String = "SlashVibe",
    subsystem: String = LogSubsystem.identifier, level: String = "notice"
) -> ProblemReportLogEntry {
    ProblemReportLogEntry(
        date: now.addingTimeInterval(-secondsAgo), level: level, subsystem: subsystem, category: "voice",
        process: process, processID: 7, message: message)
}

private func source(
    saved: @escaping @Sendable (Date) throws -> [ProblemReportLogEntry],
    currentRun: @escaping @Sendable (Date) throws -> [ProblemReportLogEntry] = { _ in [] }
) -> SystemProblemReportLogSource {
    SystemProblemReportLogSource(
        processNames: ["SlashVibe", "slashvibe-device-runtime"],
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
    @Test(.bug(id: "problem-report-firmware-privacy", "The upload could carry device text masked in the preview"),
          arguments: [("0.3.202", "0.3.202" as String?), ("0.3.202+build@example.com", nil),
                      ("0.3.202\n/Users/example", nil), ("0.3.202%40example.com", nil)])
    func previewAndUploadShareOnlyARecognizedScreenVersion(_ version: String, _ expected: String?) async throws {
        let versions = ProblemReportEnvironment(
            appVersion: "1.2.3", appBuild: "45", osVersion: "14.5.0", firmwareVersion: version)
        let log = try await source(saved: { _ in [] }).snapshot(versions)
        let report = ProblemReport(id: UUID(), userDescription: "", log: log, environment: versions)
        let endpoint = try #require(URL(string: BackendEndpointConfiguration.User.problemReportsPath))
        let request = ProblemReportUploadClient.request(for: report, endpoint: endpoint)
        let fields = try problemReportParts(of: request, body: #require(request.httpBody))

        #expect(fields["firmware_version"]?.content == expected.map { Data($0.utf8) })
        #expect(log.text.contains("\nfirmware: \(expected ?? "unknown")\n"))
        #expect(try gunzip(#require(fields["log"]?.content)) == Data(log.text.utf8))
    }

    @Test(.bug(id: "problem-report-user-folder-boundaries",
               "Part of another account's folder name survived in the preview and the attached log"),
          arguments: [
              ("shell=/Users/example smith/bin/zsh", "shell=/Users/<user>/bin/zsh"),
              ("folder=/Users/Shared Family status=failed", "folder=/Users/<user> status=failed"),
              ("folder=/Users/example PrivateLotus status=failed", "folder=/Users/<user> status=failed"),
              ("folder=/Users/Shared status=failed", "folder=/Users/Shared status=failed"),
              ("folder=/Users/example status=failed", "folder=~ status=failed"),
              ("folder=/Users/other person next=/tmp/a", "folder=/Users/<user> next=/tmp/a"),
              ("folder=/Users/Shared Family  status_code=3", "folder=/Users/<user>  status_code=3"),
              ("shell=/Users/Shared A=PrivateLotus/bin/zsh reason=timeout", "shell=/Users/<user>/bin/zsh reason=timeout"),
              (#"{"p":"/Users/example A=PrivateLotus/file"}"#, #"{"p":"/Users/<user>/file"}"#),
              (#"{"p":"/Users/example A=PrivateLotus"}"#, #"{"p":"/Users/<user>"}"#),
              (#"{"p":"/Users/Shared A=PrivateLotus"}"#, #"{"p":"/Users/<user>"}"#),
              (#"{"p":"/Users/example A=First B=Second/file","q":"/Users/Shared"}"#,
               #"{"p":"/Users/<user>/file","q":"/Users/Shared"}"#),
              (#"{"p":"\/Users\/Shared A=First B=Second\/file","q":"/Users/example"}"#,
               #"{"p":"\/Users\/<user>\/file","q":"~"}"#),
              ("shell=/Users/Shared A=First B=Second/bin status=failed", "shell=/Users/<user>/bin status=failed"),
              ("folder=/Users/Shared status=failed next=/tmp/a", "folder=/Users/Shared status=failed next=/tmp/a"),
              (#"{"p":"/Users/<user>/file","q":"~/file"}"#, #"{"p":"/Users/<user>/file","q":"~/file"}"#),
              (#"shell=/Users/Shared "PrivateLotus" Family/bin/zsh reason=timeout"#, "shell=/Users/<user>/bin/zsh reason=timeout"),
              (#"shell=/Users/Ada "PrivateLotus" Brown/bin/zsh reason=timeout"#, "shell=/Users/<user>/bin/zsh reason=timeout"),
              ("shell=/Users/Shared/bin/zsh reason=timeout", "shell=/Users/Shared/bin/zsh reason=timeout"),
              ("shell=/Users/example/bin/zsh reason=timeout", "shell=~/bin/zsh reason=timeout"),
              ("shell=/Users/Shared Family/bin/zsh reason=timeout", "shell=/Users/<user>/bin/zsh reason=timeout"),
              ("/Users/Shared Family/Documents", "/Users/<user>/Documents"),
              ("/Users/Shared/Documents", "/Users/Shared/Documents"),
              ("/Users/O'Connor/bin", "/Users/<user>/bin"),
              ("/users/example (Guest)/file", "/users/<user>/file"),
              ("/Users/One Two Three Four Five, Jr./a", "/Users/<user>/a"),
              (#"{"p":"\/Users\/Shared (Guest)\/file","q":"/Users/example/a"}"#,
               #"{"p":"\/Users\/<user>\/file","q":"~/a"}"#),
              ("path=%2FUsers%2fexample%20smith%2Fbin", "path=%2FUsers%2f<user>%2Fbin"),
              ("path=%2FUsers%2FShared%2fbin", "path=%2FUsers%2FShared%2fbin"),
              (#"{"p":"\u002fUsers\u002Fexample smith\u002Ffile"}"#, #"{"p":"\u002fUsers\u002F<user>\u002Ffile"}"#),
              (#"{"p":"/Users/Shared Family","q":"/Users/example smith"}"#,
               #"{"p":"/Users/<user>","q":"/Users/<user>"}"#),
              ("file:///Users/example%20smith", "file:///Users/<user>"),
              ("file:///Users/example+smith", "file:///Users/<user>"),
              ("/Users/example smith", "/Users/<user>"),
              ("folder=/Users/Shared Family", "folder=/Users/<user>"),
              ("folder=/Users/Shared", "folder=/Users/Shared"),
              ("folder=/Users/example", "folder=~"),
              ("path='/Users/example smith'", "path='/Users/<user>'"),
              ("path='/Users/Shared Family'", "path='/Users/<user>'"),
              (#"{"p":"/Users/Shared \"Guest\"/file"}"#, #"{"p":"/Users/<user>/file"}"#),
              (#"path=/Users/example status=failed next="retry""#, #"path=~ status=failed next="retry""#),
              ("path=/Users/O'Connor", "path=/Users/<user>"),
              ("no home for /Users/guest here\n/Users/example/a", #"no home for /Users/<user> here\n~/a"#),
          ])
    func thePreviewAndAttachmentMaskTheEntireAccountFolder(input: String, expected: String) async throws {
        let log = try await source(saved: { _ in [entry(input)] }).snapshot(environment)
        let report = ProblemReport(id: UUID(), userDescription: "", log: log, environment: environment)
        let endpoint = try #require(URL(string: BackendEndpointConfiguration.User.problemReportsPath))
        let request = ProblemReportUploadClient.request(for: report, endpoint: endpoint)
        let fields = try problemReportParts(of: request, body: #require(request.httpBody))
        let attachment = try gunzip(#require(fields["log"]?.content))

        #expect(log.text.hasSuffix("] \(expected)\n"))
        #expect(String(decoding: attachment, as: UTF8.self).hasSuffix("] \(expected)\n"))
    }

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
    func readsOnlyThisAppsProcessesFromTheLastDay() async throws {
        let log = try await source(saved: { _ in
            [
                entry("two days old", secondsAgo: 48 * 3600),
                entry("an hour old", secondsAgo: 3600),
                entry("app", secondsAgo: 30),
                entry("device helper", secondsAgo: 20, process: "slashvibe-device-runtime"),
                entry("test runner", secondsAgo: 10, process: "xctest"),
            ]
        }).snapshot(environment)

        #expect(log.text.contains("] app\n") && log.text.contains("] device helper\n"))
        #expect(log.text.contains("an hour old"))
        #expect(!log.text.contains("two days old") && !log.text.contains("test runner"))
    }

    @Test(.bug(id: "problem-report-earlier-build-lines",
               "Lines an earlier build logged with user content between two launches were sent with the report"),
          arguments: ["SlashVibe", "slashvibe-device-runtime"],
          [ProblemReportLog.Scope.last24Hours, .currentRun])
    func linesAnEarlierBuildWroteBetweenTwoLaunchesAreNotSent(
        process: String, scope: ProblemReportLog.Scope
    ) async throws {
        let read: @Sendable (Date) throws -> [ProblemReportLogEntry] = { _ in
            let earlier = [
                "keymap shell output: PRIVATE-SAMPLE",
                "server message: PRIVATE-SAMPLE",
                "device name: PRIVATE-SAMPLE",
            ].map { entry($0, secondsAgo: 60, process: process, subsystem: "ai.slashvibe.desktop") }
            return [entry("before going back", secondsAgo: 120, process: process)]
                + earlier
                + [entry("after returning", secondsAgo: 30, process: process)]
        }
        let reading = scope == .currentRun
            ? source(saved: { _ in throw NSError(domain: "LogDomain", code: 9) }, currentRun: read)
            : source(saved: read)

        let log = try await reading.snapshot(environment)
        let attachment = String(decoding: try gunzip(log.gzip), as: UTF8.self)

        #expect(log.scope == scope)
        for text in [log.text, attachment] {
            #expect(!text.contains("PRIVATE-SAMPLE"))
            #expect(text.contains("] before going back\n") && text.contains("] after returning\n"))
        }
        #expect(try gunzip(log.gzip) == Data(log.text.utf8))
    }

    @Test
    func aLineThatIsNotShownSafeToSendIsLeftOut() async throws {
        let log = try await source(saved: { _ in
            [
                entry("left out: no subsystem", subsystem: ""),
                entry("left out: truncated", subsystem: String(LogSubsystem.identifier.dropLast())),
                entry("left out: other case", subsystem: LogSubsystem.identifier.uppercased()),
                entry("left out: extended", subsystem: LogSubsystem.identifier + ".debug"),
                entry("left out: system framework", subsystem: "com.apple.network"),
                entry("left out: quotes \(LogSubsystem.identifier)", subsystem: "ai.slashvibe.desktop"),
                entry("left out: other process", process: "xctest"),
                entry("left out: debug line of a Debug build", level: "debug"),
                entry("kept"),
            ]
        }).snapshot(environment)

        #expect(log.text.contains("] kept\n"))
        #expect(!log.text.contains("left out"))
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
