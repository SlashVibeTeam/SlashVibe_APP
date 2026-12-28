import Foundation
import os
import SlashVibeDomain
import Testing
@testable import SlashVibeApplication

private let environment = ProblemReportEnvironment(
    appVersion: "1.2.3", appBuild: "45", osVersion: "14.5.0", firmwareVersion: nil)
private let readLog = ProblemReportLog(text: "what the user reads", gzip: Data([1, 2, 3]), scope: .last24Hours)

/// Answers when the test says so, and notes a read that was cancelled instead.
private final class GatedLogSource: ProblemReportLogSource {
    private let gate = AsyncStream<ProblemReportLog>.makeStream()
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    var wasCancelled: Bool { cancelled.withLock { $0 } }

    func finish() { gate.continuation.yield(readLog) }

    func snapshot(_: ProblemReportEnvironment) async throws -> ProblemReportLog {
        for await log in gate.stream { return log }
        cancelled.withLock { $0 = true }
        throw CancellationError()
    }
}

/// A wait that ends when the test says so, and notes the lengths asked for and a wait that was cancelled instead.
private final class GatedSleep: Sendable {
    private let gate = AsyncStream<Void>.makeStream()
    private let state = OSAllocatedUnfairLock(initialState: (asked: [Duration](), cancelled: false))

    var asked: [Duration] { state.withLock { $0.asked } }
    var wasCancelled: Bool { state.withLock { $0.cancelled } }

    func end() { gate.continuation.yield() }

    func sleep(_ duration: Duration) async throws {
        state.withLock { $0.asked.append(duration) }
        for await _ in gate.stream { return }
        state.withLock { $0.cancelled = true }
        throw CancellationError()
    }
}

/// Records what it was given and answers from a script; without an answer the send stays in flight.
private actor ScriptedUploader: ProblemReportUploadPort {
    private(set) var reports: [ProblemReport] = []
    private(set) var cancelledSends = 0
    private var answers: [Result<String, ProblemReportUploadError>]

    init(_ answers: [Result<String, ProblemReportUploadError>]) {
        self.answers = answers
    }

    func upload(_ report: ProblemReport) async throws -> String {
        reports.append(report)
        guard !answers.isEmpty else {
            for await _ in AsyncStream<Never>.makeStream().stream {}
            cancelledSends += 1
            throw CancellationError()
        }
        return try answers.removeFirst().get()
    }
}

@MainActor
@Suite("Problem report model")
struct ProblemReportModelTests {
    private func openedModel(
        _ uploader: ScriptedUploader, waits: GatedSleep? = nil
    ) async throws -> ProblemReportModel {
        let source = GatedLogSource()
        let model = if let waits {
            ProblemReportModel(environment: environment, logSource: source, uploader: uploader,
                               sleep: { try await waits.sleep($0) })
        } else {
            ProblemReportModel(environment: environment, logSource: source, uploader: uploader)
        }
        model.open()
        source.finish()
        try #require(await eventuallyHolds { await model.logState == .ready(readLog) })
        return model
    }

    private func settle(_ model: ProblemReportModel, at state: ProblemReportModel.SendState) async throws {
        try #require(await eventuallyHolds { await model.sendState == state })
    }

    @Test
    func nothingCanBeSentUntilTheLogIsRead() async throws {
        let uploader = ScriptedUploader([.success("SV-1")])
        let source = GatedLogSource()
        let model = ProblemReportModel(environment: environment, logSource: source, uploader: uploader)
        model.open()

        #expect(!model.canSend)
        model.send()
        #expect(model.sendState == .editing)

        source.finish()
        try #require(await eventuallyHolds { await model.canSend })
        #expect(await uploader.reports.isEmpty)
    }

    @Test
    func sendsTheLogOnScreenAndThenNoMore() async throws {
        let uploader = ScriptedUploader([.success("SV-1")])
        let model = try await openedModel(uploader)
        model.userDescription = "it stopped"

        model.send()
        try await settle(model, at: .sent(reportID: "SV-1"))
        model.send()

        #expect(!model.canSend)
        let reports = await uploader.reports
        #expect(reports.map(\.log) == [readLog])
        #expect(reports.map(\.userDescription) == ["it stopped"])
        #expect(reports.map(\.environment) == [environment])
    }

    @Test
    func aFailedSendKeepsTheWordsAndARetryIsTheSameReport() async throws {
        let uploader = ScriptedUploader([.failure(.retryable), .failure(.rejected), .success("SV-1")])
        let model = try await openedModel(uploader)
        model.userDescription = "it stopped"

        model.send()
        try await settle(model, at: .failed(.retryable))
        #expect(model.userDescription == "it stopped")
        model.send()
        try await settle(model, at: .failed(.rejected))
        model.userDescription = "it stopped twice"
        model.send()
        try await settle(model, at: .sent(reportID: "SV-1"))

        let ids = await uploader.reports.map(\.id)
        #expect(ids.count == 3)
        #expect(ids.first == ids.dropFirst().first)
        #expect(ids.last != ids.first)
    }

    @Test
    func pressingSendAgainWhileSendingDoesNotSendTwice() async throws {
        let uploader = ScriptedUploader([])
        let model = try await openedModel(uploader)

        model.send()
        model.send()

        #expect(model.sendState == .sending)
        #expect(!model.canSend)
        try #require(await eventuallyHolds { await uploader.reports.count == 1 })
        model.close()
        #expect(model.sendState == .editing)
    }

    @Test
    func closingTheDialogCancelsASendInProgress() async throws {
        let uploader = ScriptedUploader([])
        let model = try await openedModel(uploader)
        model.send()
        try #require(await eventuallyHolds { await uploader.reports.count == 1 })

        model.close()

        #expect(await eventuallyHolds { await uploader.cancelledSends == 1 })
    }

    @Test
    func aRateLimitedReportCannotBeSentUntilTheNamedWaitIsOver() async throws {
        let limited = ProblemReportUploadError.rateLimited(retryAfterSeconds: 90)
        let uploader = ScriptedUploader([.failure(limited), .success("SV-1")])
        let waits = GatedSleep()
        let model = try await openedModel(uploader, waits: waits)
        model.send()
        try await settle(model, at: .failed(limited))

        #expect(!model.canSend)
        model.userDescription = "new words"
        #expect(!model.canSend)
        model.send()
        #expect(model.sendState == .failed(limited))
        try #require(await eventuallyHolds { waits.asked == [.seconds(90)] })

        waits.end()
        try await settle(model, at: .editing)

        #expect(model.canSend)
        model.send()
        try await settle(model, at: .sent(reportID: "SV-1"))
    }

    @Test(arguments: [nil, 0])
    func aRateLimitWithoutAWaitLeavesSendAvailable(seconds: Int?) async throws {
        let limited = ProblemReportUploadError.rateLimited(retryAfterSeconds: seconds)
        let model = try await openedModel(ScriptedUploader([.failure(limited)]))

        model.send()
        try await settle(model, at: .failed(limited))

        #expect(model.canSend)
    }

    @Test
    func closingTheDialogEndsTheWaitOfARateLimit() async throws {
        let limited = ProblemReportUploadError.rateLimited(retryAfterSeconds: 90)
        let waits = GatedSleep()
        let model = try await openedModel(ScriptedUploader([.failure(limited)]), waits: waits)
        model.send()
        try #require(await eventuallyHolds { waits.asked.count == 1 })

        model.close()

        #expect(await eventuallyHolds { waits.wasCancelled })
    }

    @Test
    func theLongestWaitABackendCanNameKeepsSendUnavailable() async throws {
        let limited = ProblemReportUploadError.rateLimited(retryAfterSeconds: .max)
        let model = try await openedModel(ScriptedUploader([.failure(limited)]))
        defer { model.close() }

        model.send()
        try await settle(model, at: .failed(limited))

        #expect(!model.canSend)
    }

    @Test
    func aDescriptionOverTheLimitCannotBeSent() async throws {
        let model = try await openedModel(ScriptedUploader([]))

        model.userDescription = String(repeating: "a", count: ProblemReport.descriptionLimit)
        #expect(model.canSend)
        model.userDescription += "a"

        #expect(model.isDescriptionTooLong)
        #expect(!model.canSend)
        model.send()
        #expect(model.sendState == .editing)
    }

    @Test
    func closingTheDialogStopsReadingTheLog() async throws {
        let source = GatedLogSource()
        let model = ProblemReportModel(environment: environment, logSource: source, uploader: ScriptedUploader([]))
        model.open()

        model.close()

        #expect(await eventuallyHolds { source.wasCancelled })
        #expect(model.logState == .reading)
    }
}
