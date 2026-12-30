import Foundation
import Testing
import SlashVibeDeviceProtocols
@testable import SlashVibeDeviceClient

/// The publisher's handling of in-flight, pending, resend, rejection and lost results.
/// Contract: the Mac side of "Session state synchronization" in the firmware repo's USB communication refactor document.
@Suite
struct DeviceRuntimeIPCProjectionPublisherTests {
    private static let generation = EndpointBindingGeneration(rawValue: 3)
    private static let digestMismatch = USBSnapshotRejectReason.digestMismatch
    private static let resultTimeout = Duration.seconds(5)
    private static let refusalRetryDelay = Duration.seconds(30)

    @Test
    func commitAdvancesTheBaselineAndIdenticalContentIsNotSentAgain() async throws {
        let harness = Harness()
        defer { harness.stop() }

        let submitted = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(submitted == .submitted)
        let full = try await harness.transactionWritten(at: 0)
        #expect(full.mode == .full && full.snapshotNumber == 1 && full.targetVersion == 1)

        harness.transport.deliver(.committed(version: full.targetVersion, digest: full.digest, duplicate: false), for: full)
        let first = await harness.commits.wait(until: 1)
        #expect(first == [.applied(binding: Self.generation, snapshotNumber: 1, snapshot: Self.snapshot(1, elapsed: 1))])

        let next = await harness.publish(Self.snapshot(2, elapsed: 2))
        #expect(next == .submitted)
        let delta = try await harness.transactionWritten(at: 1)
        #expect(delta.mode == .delta && delta.snapshotNumber == 2 && delta.targetVersion == 2)
        harness.transport.deliver(.committed(version: delta.targetVersion, digest: delta.digest, duplicate: false), for: delta)
        let second = await harness.commits.wait(until: 2)
        #expect(second.last == .applied(binding: Self.generation, snapshotNumber: 2, snapshot: Self.snapshot(2, elapsed: 2)))

        let identical = await harness.publish(Self.snapshot(3, elapsed: 2))
        #expect(identical == .unchanged)
        #expect(harness.transport.writeCount == 2)

        // The next device action references transaction 3, not the fourth projected snapshot.
        let changed = Self.snapshot(4, elapsed: 3)
        let receipt = await harness.publish(changed)
        #expect(receipt == .submitted)
        try await harness.commit(at: 2)
        let applied = await harness.commits.wait(until: 3)
        #expect(applied.last == .applied(binding: Self.generation, snapshotNumber: 3, snapshot: changed))
    }

    @Test(.bug(id: "screen-recovery-unchanged-board", "An unchanged board stayed unusable after recovery"),
          arguments: [false, true])
    func recoveryNeedsANewCommitEvenOnTheSameWireBinding(previouslyApplied: Bool) async throws {
        let harness = Harness()
        defer { harness.stop() }
        let original = Self.snapshot(1, elapsed: 1)
        let recovered = Self.snapshot(2, elapsed: 1)
        let connection = UUID()
        #expect(await harness.publish(original, connectionID: UUID()) == .submitted)
        if previouslyApplied {
            try await harness.commit(at: 0)
            _ = await harness.commits.wait(until: 1)
        }
        try #require(await harness.publish(recovered, connectionID: connection) == .submitted)
        let retry = try await harness.transactionWritten(at: 1)
        #expect(retry.mode == .full && retry.snapshotNumber == 2)
        if !previouslyApplied { try await harness.commit(at: 0) }
        try await harness.commit(at: 1)
        let applied = await harness.commits.wait(until: previouslyApplied ? 2 : 1)
        #expect(applied.last == .applied(binding: Self.generation, snapshotNumber: 2, snapshot: recovered))
        #expect(await harness.publish(Self.snapshot(3, elapsed: 1), connectionID: connection) == .unchanged)
    }

    @Test
    func resultsThatDoNotMatchTheInFlightSnapshotAreIgnored() async throws {
        let harness = Harness()
        defer { harness.stop() }

        let submitted = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(submitted == .submitted)
        let inFlight = try await harness.transactionWritten(at: 0)
        harness.transport.deliver(.committed(version: inFlight.targetVersion, digest: inFlight.digest ^ 1, duplicate: false), for: inFlight)
        harness.transport.deliver(
            .committed(version: inFlight.targetVersion, digest: inFlight.digest, duplicate: false),
            for: TransactionHeader(snapshotNumber: inFlight.snapshotNumber + 9, targetVersion: inFlight.targetVersion, digest: inFlight.digest))
        harness.transport.deliver(
            .committed(version: inFlight.targetVersion, digest: inFlight.digest, duplicate: false),
            for: inFlight, generation: EndpointBindingGeneration(rawValue: 2))
        try await Task.sleep(for: .milliseconds(100))
        let ignored = await harness.commits.all
        #expect(ignored.isEmpty)

        // That one is still in flight: publishing again triggers a resend, not a new transaction.
        let resent = await harness.publish(Self.snapshot(2, elapsed: 2))
        #expect(resent == .submitted)
        #expect(harness.transport.writeCount == 2)
        #expect(harness.transport.framesWritten(at: 1) == harness.transport.framesWritten(at: 0))
        harness.transport.deliver(.committed(version: inFlight.targetVersion, digest: inFlight.digest, duplicate: false), for: inFlight)
        let commits = await harness.commits.wait(until: 1)
        #expect(commits.count == 1)
    }

    @Test
    func baselineMismatchRebuildsTheBaselineWithAFullSnapshot() async throws {
        let harness = Harness()
        defer { harness.stop() }

        let submitted = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(submitted == .submitted)
        try await harness.commit(at: 0)
        let applied = await harness.commits.wait(until: 1)
        #expect(applied.count == 1)
        let next = await harness.publish(Self.snapshot(2, elapsed: 2))
        #expect(next == .submitted)
        let delta = try await harness.transactionWritten(at: 1)

        harness.transport.deliver(.rejected(reason: USBSnapshotRejectReason.baselineMismatch), for: delta)
        let refused = await harness.commits.wait(until: 2)
        #expect(refused.last == .rejected(binding: Self.generation, sequence: 2, reason: USBSnapshotRejectReason.baselineMismatch))
        let rebuilt = try await harness.transactionWritten(at: 2)
        #expect(rebuilt.mode == .full && rebuilt.snapshotNumber == 3 && rebuilt.baseVersion == 0)
    }

    @Test
    func invalidPayloadIsRetriedImmediatelyOnlyOnTheFirstRefusalInARow() async throws {
        let harness = Harness()
        defer { harness.stop() }
        let invalidPayload = USBSnapshotRejectReason.invalidPayload

        let submitted = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(submitted == .submitted)
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        harness.transport.deliver(.rejected(reason: invalidPayload), for: try await harness.transactionWritten(at: 0))
        let first = await harness.commits.wait(until: 1)
        #expect(first.first == .rejected(binding: Self.generation, sequence: 1, reason: invalidPayload))
        // Start another one and try again.
        let retry = try await harness.transactionWritten(at: 1)
        #expect(retry.snapshotNumber == 2)
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 2)
        harness.transport.deliver(.rejected(reason: invalidPayload), for: retry)
        let second = await harness.commits.wait(until: 2)
        #expect(second.count == 2)
        try await harness.waitForSleeps(of: Self.refusalRetryDelay, count: 1)
        // Publishing the same content again sends nothing.
        let refused = await harness.publish(Self.snapshot(2, elapsed: 1))
        #expect(refused == .unchanged)
        #expect(harness.transport.writeCount == 2)

        // Changed content is sent within the result wait, and a further refusal brings no immediate retry.
        let changed = await harness.publish(Self.snapshot(3, elapsed: 1, title: "renamed"))
        #expect(changed == .submitted)
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 3)
        await harness.clock.advanceAll()
        let paced = try await harness.transactionWritten(at: 2)
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 4)
        harness.transport.deliver(.rejected(reason: invalidPayload), for: paced)
        try await harness.waitForSleeps(of: Self.refusalRetryDelay, count: 2)
        #expect(harness.transport.writeCount == 3)

        // A new connection starts over: it sends at once and retries at once.
        let rebound = EndpointBindingGeneration(rawValue: 4)
        _ = await harness.publish(Self.snapshot(4, elapsed: 1, title: "renamed"), generation: rebound)
        harness.transport.deliver(
            .rejected(reason: invalidPayload), for: try await harness.transactionWritten(at: 3), generation: rebound)
        let again = try await harness.transactionWritten(at: 4)
        #expect(again.snapshotNumber == 2)
    }

    @Test
    func capacityAndDigestMismatchesAreReportedWithoutImmediateRetry() async throws {
        let harness = Harness()
        defer { harness.stop() }

        let submitted = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(submitted == .submitted)
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: try await harness.transactionWritten(at: 0))
        let first = await harness.commits.wait(until: 1)
        #expect(first == [.rejected(binding: Self.generation, sequence: 1, reason: Self.digestMismatch)])
        #expect(harness.transport.writeCount == 1)
        let unchanged = await harness.publish(Self.snapshot(2, elapsed: 1))
        #expect(unchanged == .unchanged)
        #expect(harness.transport.writeCount == 1)

        // Changed content is sent at once; insufficient capacity is likewise not retried immediately.
        let changed = await harness.publish(Self.snapshot(3, elapsed: 2, title: "renamed"))
        #expect(changed == .submitted)
        let capacity = try await harness.transactionWritten(at: 1)
        harness.transport.deliver(.rejected(reason: USBSnapshotRejectReason.capacityExceeded), for: capacity)
        let second = await harness.commits.wait(until: 2)
        #expect(second.last == .rejected(binding: Self.generation, sequence: 3, reason: USBSnapshotRejectReason.capacityExceeded))
        #expect(harness.transport.writeCount == 2)
        let sameAgain = await harness.publish(Self.snapshot(4, elapsed: 3, title: "renamed"))
        #expect(sameAgain == .unchanged)
    }

    @Test
    func aRefusedSnapshotOnlyGivesUpItsOwnContent() async throws {
        let harness = Harness()
        defer { harness.stop() }

        let first = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(first == .submitted)
        let second = await harness.publish(Self.snapshot(2, elapsed: 2, title: "renamed"))
        #expect(second == .submitted)
        let refused = try await harness.transactionWritten(at: 0)
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: refused)

        // The content queued behind has not been sent yet and goes out as usual; the rejected one was not committed, so it is a full snapshot.
        let queued = try await harness.transactionWritten(at: 2)
        #expect(queued.snapshotNumber == 2 && queued.mode == .full)
        harness.transport.deliver(.committed(version: queued.targetVersion, digest: queued.digest, duplicate: false), for: queued)
        let commits = await harness.commits.wait(until: 2)
        #expect(commits == [
            .rejected(binding: Self.generation, sequence: 1, reason: Self.digestMismatch),
            .applied(binding: Self.generation, snapshotNumber: 2, snapshot: Self.snapshot(2, elapsed: 2, title: "renamed")),
        ])
    }

    @Test
    func aSnapshotWhoseResultIsLostIsReplacedByAFullOneWithTheLatestContent() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(1, elapsed: 1))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        try await harness.commit(at: 0)
        _ = await harness.commits.wait(until: 1)

        _ = await harness.publish(Self.snapshot(2, elapsed: 2))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 2)
        let lost = try await harness.transactionWritten(at: 1)
        _ = await harness.publish(Self.snapshot(3, elapsed: 3))
        _ = await harness.publish(Self.snapshot(4, elapsed: 4))
        #expect(harness.transport.writeCount == 3)

        await harness.clock.advanceAll()
        let full = try await harness.transactionWritten(at: 3)
        #expect(full.mode == .full && full.snapshotNumber == 3)
        #expect(full.baseVersion == 0 && full.targetVersion == 1)
        try await harness.waitForSleeps(of: Self.resultTimeout * 2, count: 1)

        harness.transport.deliver(.committed(version: lost.targetVersion, digest: lost.digest, duplicate: false), for: lost)
        try await harness.commit(at: 3)
        let commits = await harness.commits.wait(until: 2)
        #expect(commits == [
            .applied(binding: Self.generation, snapshotNumber: 1, snapshot: Self.snapshot(1, elapsed: 1)),
            .applied(binding: Self.generation, snapshotNumber: 3, snapshot: Self.snapshot(4, elapsed: 4)),
        ])
        #expect(harness.transport.writeCount == 4)
    }

    @Test
    func aDeviceThatNeverAnswersIsResentLessOftenAndReportedOnce() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(1, elapsed: 1))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(10), count: 1)
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(20), count: 1)
        // Publishing the same content again is not news, so the wait stays long.
        _ = await harness.publish(Self.snapshot(2, elapsed: 1))
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(30), count: 1)
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(30), count: 2)

        #expect(harness.reports.count(of: "snapshot.unconfirmed") == 1)
    }

    @Test
    func contentThatChangesWhileTheDeviceIsSilentGoesOutWithinTheUsualResultWait() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(1, elapsed: 1))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(10), count: 1)

        let renamed = Self.snapshot(2, elapsed: 1, title: "renamed")
        _ = await harness.publish(renamed)
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 2)
        await harness.clock.advance(duration: Self.resultTimeout)
        // Write 2 is the one resend of the unanswered snapshot; write 3 carries the change.
        let changed = try await harness.transactionWritten(at: 3)
        #expect(changed.mode == .full && changed.snapshotNumber == 3)
        try await harness.commit(at: 3)
        let commits = await harness.commits.wait(until: 1)
        #expect(commits == [.applied(binding: Self.generation, snapshotNumber: 3, snapshot: renamed)])
    }

    @Test
    func aRunningClockAloneDoesNotShortenTheWaitOnASilentDevice() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(1, elapsed: 1))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(10), count: 1)
        _ = await harness.publish(Self.snapshot(2, elapsed: 2))
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(20), count: 1)
        _ = await harness.publish(Self.snapshot(3, elapsed: 3))
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(30), count: 1)

        // Writes 2 and 4 are resends; write 5 is the third full snapshot and carries the latest time.
        try await harness.commit(at: 5)
        let commits = await harness.commits.wait(until: 1)
        #expect(commits == [.applied(binding: Self.generation, snapshotNumber: 4, snapshot: Self.snapshot(3, elapsed: 3))])
    }

    @Test
    func aResultOrANewConnectionRestoresTheUsualResultWait() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(1, elapsed: 1))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(10), count: 1)
        try await harness.commit(at: 1)
        _ = await harness.commits.wait(until: 1)

        _ = await harness.publish(Self.snapshot(2, elapsed: 2))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 2)
        await harness.clock.advanceAll()
        try await harness.waitForSleeps(of: .seconds(10), count: 2)
        // A silence that starts after an answer is reported again.
        #expect(harness.reports.count(of: "snapshot.unconfirmed") == 2)

        _ = await harness.publish(Self.snapshot(3, elapsed: 2), generation: EndpointBindingGeneration(rawValue: 4))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 3)
    }

    @Test
    func refusedContentIsSentAtOnceOverARecoveredConnectionOnTheSameWireBinding() async throws {
        let harness = Harness()
        defer { harness.stop() }
        let content = Self.snapshot(1, elapsed: 1)
        _ = await harness.publish(content, connectionID: UUID())
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: try await harness.transactionWritten(at: 0))
        try await harness.waitForSleeps(of: Self.refusalRetryDelay, count: 1)

        let recovered = await harness.publish(content, connectionID: UUID())

        #expect(recovered == .submitted)
        let rebuilt = try await harness.transactionWritten(at: 1)
        #expect(rebuilt.mode == .full && rebuilt.snapshotNumber == 2)
    }

    @Test
    func aRecoverySnapshotTheLinkDoesNotTakeIsReported() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(1, elapsed: 1))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        harness.transport.failNextWrite(with: .unavailable)
        await harness.clock.advanceAll()

        try #require(await eventuallyHolds { harness.reports.count(of: "snapshot.unsent") == 1 })
        #expect(harness.reports.fields(of: "snapshot.unsent")?["receipt"] == "unavailable")
    }

    @Test
    func refusedContentIsSentAgainAfterADelayUntilTheDeviceTakesIt() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(1, elapsed: 1))
        try await harness.commit(at: 0)
        _ = await harness.commits.wait(until: 1)
        _ = await harness.publish(Self.snapshot(2, elapsed: 2))
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: try await harness.transactionWritten(at: 1))

        try await harness.waitForSleeps(of: Self.refusalRetryDelay, count: 1)
        #expect(harness.transport.writeCount == 2)
        await harness.clock.advanceAll()
        let retry = try await harness.transactionWritten(at: 2)
        #expect(retry.mode == .full && retry.snapshotNumber == 3)
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: retry)

        try await harness.waitForSleeps(of: Self.refusalRetryDelay, count: 2)
        #expect(harness.transport.writeCount == 3)
        await harness.clock.advanceAll()
        let secondRetry = try await harness.transactionWritten(at: 3)
        #expect(secondRetry.mode == .full && secondRetry.snapshotNumber == 4)
        try await harness.commit(at: 3)
        let commits = await harness.commits.wait(until: 4)
        #expect(commits.last == .applied(binding: Self.generation, snapshotNumber: 4, snapshot: Self.snapshot(2, elapsed: 2)))
    }

    @Test
    func changedContentGoesOutAtOnceAfterOneRefusalAndEveryFiveSecondsWhileTheDeviceKeepsRefusing() async throws {
        let harness = Harness()
        defer { harness.stop() }
        func named(_ title: String, _ sequence: UInt64) -> DisplaySnapshot {
            Self.snapshot(sequence, elapsed: 1, title: title)
        }

        _ = await harness.publish(named("a", 1))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: try await harness.transactionWritten(at: 0))
        _ = await harness.commits.wait(until: 1)
        try await harness.waitForSleeps(of: Self.refusalRetryDelay, count: 1)

        let first = await harness.publish(named("b", 2))
        #expect(first == .submitted)
        let atOnce = try await harness.transactionWritten(at: 1)
        #expect(atOnce.mode == .full && atOnce.snapshotNumber == 2 && atOnce.baseVersion == 0)
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 2)

        // Content queued behind the second refusal in a row waits. Write 2 is the resend of the unanswered snapshot.
        _ = await harness.publish(named("c", 3))
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: atOnce)
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 3)
        #expect(harness.transport.writeCount == 3)

        // Content that keeps changing neither sends nor restarts the wait.
        let begun = await harness.clock.requestedDurations.count
        let d = await harness.publish(named("d", 4))
        let e = await harness.publish(named("e", 5))
        #expect(d == .submitted && e == .submitted)
        try await Task.sleep(for: .milliseconds(100))
        let later = await harness.clock.requestedDurations.count
        #expect(later == begun)
        #expect(harness.transport.writeCount == 3)
        await harness.clock.advanceAll()
        let paced = try await harness.transactionWritten(at: 3)
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 4)
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: paced)
        try await harness.waitForSleeps(of: Self.refusalRetryDelay, count: 2)

        // A change during the half-minute wait cuts it to the result wait.
        _ = await harness.publish(named("f", 6))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 5)
        #expect(harness.transport.writeCount == 4)
        await harness.clock.advanceAll()
        try await harness.commit(at: 4)
        let commits = await harness.commits.wait(until: 4)
        #expect(commits.last == .applied(binding: Self.generation, snapshotNumber: 4, snapshot: named("f", 6)))

        // After a commit, the next refusal is a first one again.
        _ = await harness.publish(named("g", 7))
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: try await harness.transactionWritten(at: 5))
        _ = await harness.commits.wait(until: 5)
        _ = await harness.publish(named("h", 8))
        #expect(harness.transport.writeCount == 7)
    }

    @Test
    func refusedContentWhoseRunningTimeAloneAdvancesIsSentOnlyEveryHalfMinute() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(0, elapsed: 0))
        try await harness.waitForSleeps(of: Self.resultTimeout, count: 1)
        var second = 0
        for round in 0..<2 {
            // The answer arrives a second late, so a newer tick is already queued behind the snapshot it refuses.
            second += 1
            _ = await harness.publish(Self.snapshot(UInt64(second), elapsed: second))
            harness.transport.deliver(
                .rejected(reason: Self.digestMismatch), for: try await harness.transactionWritten(at: round * 2))
            _ = await harness.commits.wait(until: round + 1)
            try await harness.waitForSleeps(of: Self.refusalRetryDelay, count: round + 1)
            for _ in 1..<30 {
                second += 1
                let receipt = await harness.publish(Self.snapshot(UInt64(second), elapsed: second))
                #expect(receipt == .unchanged)
            }
            // One snapshot and its one resend for each half minute.
            #expect(harness.transport.writeCount == (round + 1) * 2)
            await harness.clock.advanceAll()
            try await harness.waitForSleeps(of: Self.resultTimeout, count: round + 2)
        }

        try await harness.commit(at: 4)
        let commits = await harness.commits.wait(until: 3)
        #expect(commits.last == .applied(binding: Self.generation, snapshotNumber: 3, snapshot: Self.snapshot(60, elapsed: 60)))
    }

    @Test
    func refusedContentIsSentWhenPublishedAgainAfterTheLinkDroppedTheContentBehindIt() async throws {
        let harness = Harness()
        defer { harness.stop() }

        _ = await harness.publish(Self.snapshot(1, elapsed: 1))
        let refused = try await harness.transactionWritten(at: 0)
        _ = await harness.publish(Self.snapshot(2, elapsed: 1, title: "renamed"))
        harness.transport.loseNextContext()
        harness.transport.deliver(.rejected(reason: Self.digestMismatch), for: refused)
        _ = await harness.commits.wait(until: 1)
        #expect(harness.transport.writeCount == 2)

        let again = await harness.publish(Self.snapshot(3, elapsed: 2))
        #expect(again == .submitted)
        #expect(harness.transport.writeCount == 3)
    }

    @Test
    func contentThatCannotBeEncodedIsAttemptedAgainOnlyWhenMoreThanItsRunningTimeChanges() async {
        let harness = Harness()
        defer { harness.stop() }
        // One card more than the transport double's device holds.
        let tooMany = 33

        let first = await harness.publish(Self.snapshot(1, elapsed: 1, cards: tooMany))
        #expect(first == .rejected)
        let ticked = await harness.publish(Self.snapshot(2, elapsed: 2, cards: tooMany))
        #expect(ticked == .unchanged)
        let fitting = await harness.publish(Self.snapshot(3, elapsed: 2))
        #expect(fitting == .submitted)
        #expect(harness.transport.writeCount == 1)
    }

    @Test
    func aNewBindingGenerationStartsOverWithAFullSnapshot() async throws {
        let harness = Harness()
        defer { harness.stop() }

        let submitted = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(submitted == .submitted)
        try await harness.commit(at: 0)
        let applied = await harness.commits.wait(until: 1)
        #expect(applied.count == 1)

        let rebound = EndpointBindingGeneration(rawValue: 4)
        let next = await harness.publish(Self.snapshot(2, elapsed: 2), generation: rebound)
        #expect(next == .submitted)
        let full = try await harness.transactionWritten(at: 1)
        #expect(full.mode == .full && full.snapshotNumber == 1 && full.targetVersion == 1)
    }

    @Test
    func writeFailuresAreReportedAndLeaveTheContentRetryable() async throws {
        let harness = Harness()
        defer { harness.stop() }

        harness.transport.failNextWrite(with: .unavailable)
        let unavailable = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(unavailable == .unavailable)
        harness.transport.failNextWrite(with: .superseded)
        let superseded = await harness.publish(Self.snapshot(2, elapsed: 1))
        #expect(superseded == .superseded)

        let submitted = await harness.publish(Self.snapshot(3, elapsed: 1))
        #expect(submitted == .submitted)
        let late = try await harness.transactionWritten(at: 2)
        harness.transport.deliver(.committed(version: late.targetVersion, digest: late.digest, duplicate: false), for: late)
        let commits = await harness.commits.wait(until: 1)
        #expect(commits.count == 1)
    }

    @Test
    func contentQueuedBehindAFailedWriteNeverReplacesNewerContentOnTheScreen() async throws {
        let harness = Harness()
        defer { harness.stop() }

        harness.transport.failNextWrite(with: .unavailable)
        harness.transport.duringNextWrite {
            _ = await harness.publish(Self.snapshot(2, elapsed: 2))
        }
        let failed = await harness.publish(Self.snapshot(1, elapsed: 1))
        #expect(failed == .unavailable)

        // Write 0 is the failed one and write 1 its resend, triggered by the content queued during it.
        _ = await harness.publish(Self.snapshot(3, elapsed: 3))
        try await harness.commit(at: 2)
        _ = await harness.commits.wait(until: 1)
        _ = await harness.publish(Self.snapshot(4, elapsed: 4))
        try await harness.commit(at: 3)
        let commits = await harness.commits.wait(until: 2)
        #expect(commits == [
            .applied(binding: Self.generation, snapshotNumber: 2, snapshot: Self.snapshot(3, elapsed: 3)),
            .applied(binding: Self.generation, snapshotNumber: 3, snapshot: Self.snapshot(4, elapsed: 4)),
        ])
        #expect(harness.transport.writeCount == 4)
    }

    // MARK: - Helpers

    private static func snapshot(
        _ sequence: UInt64, elapsed: Int, title: String = "\u{4EFB}\u{52A1}", cards: Int = 1
    ) -> DisplaySnapshot {
        DisplaySnapshot(
            sequence: sequence, mode: .multiTaskBoard,
            taskBoard: TaskBoardSnapshot(
                cards: (0..<cards).map {
                    TaskCardSnapshot(
                        id: "session-\($0)", providerCode: .claudeCode, title: title, boardState: .run, progressText: "",
                        elapsedSeconds: elapsed)
                },
                selectedCardID: "session-0",
                generatedAt: Date(timeIntervalSince1970: 0)),
            generatedAt: Date(timeIntervalSince1970: 0))
    }

    /// Header fields of an already written transaction, read after the first fragment's fragment header.
    struct TransactionHeader {
        let snapshotNumber: UInt64
        let mode: USBSnapshotTransactionMode
        let baseVersion: UInt32
        let targetVersion: UInt32
        let digest: UInt32

        init(_ frames: [ScreenPacketFrame]) throws {
            let payload = try #require(frames.first?.payload)
            let transaction = payload.dropFirst(USBSnapshotFragmenter.headerLength)
            mode = try #require(USBSnapshotTransactionMode(rawValue: transaction[transaction.startIndex + 1]))
            snapshotNumber = Self.read(transaction, 2, 8)
            baseVersion = UInt32(Self.read(transaction, 10, 4))
            targetVersion = UInt32(Self.read(transaction, 14, 4))
            digest = UInt32(Self.read(transaction, 18, 4))
        }

        init(snapshotNumber: UInt64, targetVersion: UInt32, digest: UInt32) {
            self.snapshotNumber = snapshotNumber
            self.targetVersion = targetVersion
            self.digest = digest
            mode = .delta
            baseVersion = 0
        }

        private static func read(_ data: Data, _ offset: Int, _ count: Int) -> UInt64 {
            (0..<count).reduce(UInt64(0)) {
                $0 | UInt64(data[data.startIndex + offset + $1]) << (8 * UInt64($1))
            }
        }
    }

    private final class ProjectionTransportDouble: DisplayProjectionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let results: AsyncStream<DisplaySnapshotResult>.Continuation
        private var writes: [[ScreenPacketFrame]] = []
        private var nextReceipt: DisplayProjectionReceipt?
        private var losesNextContext = false
        private var nextWriteAction: (@Sendable () async -> Void)?

        let snapshotResults: AsyncStream<DisplaySnapshotResult>

        init() {
            (snapshotResults, results) = AsyncStream.makeStream(of: DisplaySnapshotResult.self)
        }

        var hasCurrentProjectionBinding: Bool { true }

        func currentProjectionContext(
            expectedGeneration: EndpointBindingGeneration
        ) -> CDCProjectionContext? {
            let lost = lock.withLock {
                defer { losesNextContext = false }
                return losesNextContext
            }
            if lost { return nil }
            return CDCProjectionContext(
                binding: CDCSessionBinding(
                    source: ObjectIdentifier(self), sessionID: 7, generation: expectedGeneration.rawValue),
                deviceInfo: ScreenDeviceInfo(firmwareVersion: "0.3.186", taskCapacity: 32))
        }

        func publishProjection(
            _ frames: [ScreenPacketFrame],
            context: CDCProjectionContext
        ) async -> DisplayProjectionReceipt {
            let (receipt, action): (DisplayProjectionReceipt, (@Sendable () async -> Void)?) = lock.withLock {
                writes.append(frames)
                let taken = (nextReceipt ?? .submitted, nextWriteAction)
                nextReceipt = nil
                nextWriteAction = nil
                return taken
            }
            await action?()
            // As with the real IPC request, nothing is handed over from a cancelled task.
            return Task.isCancelled ? .unavailable : receipt
        }

        var writeCount: Int { lock.withLock { writes.count } }

        func framesWritten(at index: Int) -> [ScreenPacketFrame] { lock.withLock { writes[index] } }

        /// Waits until the write count is not less than `count`; on timeout records a failure and throws.
        func wait(
            writeCount count: Int,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            try #require(
                await eventuallyHolds(sourceLocation: sourceLocation) { self.writeCount >= count },
                sourceLocation: sourceLocation
            )
        }

        /// The next lookup finds no connection, as when the link drops between two writes.
        func loseNextContext() {
            lock.withLock { losesNextContext = true }
        }

        func failNextWrite(with receipt: DisplayProjectionReceipt) {
            lock.withLock { nextReceipt = receipt }
        }

        /// Runs `action` once, while the next write is under way.
        func duringNextWrite(_ action: @escaping @Sendable () async -> Void) {
            lock.withLock { nextWriteAction = action }
        }

        func deliver(
            _ outcome: USBSnapshotResult.Outcome,
            for transaction: TransactionHeader,
            generation: EndpointBindingGeneration = DeviceRuntimeIPCProjectionPublisherTests.generation
        ) {
            results.yield(DisplaySnapshotResult(
                result: USBSnapshotResult(snapshotNumber: transaction.snapshotNumber, outcome: outcome),
                bindingGeneration: generation))
        }
    }

    private final class CommitLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [DisplayProjectionCommit] = []

        func append(_ commit: DisplayProjectionCommit) {
            lock.withLock { items.append(commit) }
        }

        var all: [DisplayProjectionCommit] { lock.withLock { items } }

        /// Waits for at least `count` commit notifications.
        func wait(
            until count: Int,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async -> [DisplayProjectionCommit] {
            await eventuallyHolds(sourceLocation: sourceLocation) { self.all.count >= count }
            return all
        }
    }

    private final class ReportLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(event: String, fields: [String: String])] = []

        func append(_ event: String, _ fields: [String: String]) {
            lock.withLock { items.append((event, fields)) }
        }

        func count(of event: String) -> Int {
            lock.withLock { items.filter { $0.event == event }.count }
        }

        func fields(of event: String) -> [String: String]? {
            lock.withLock { items.last { $0.event == event }?.fields }
        }
    }

    private final class Harness: @unchecked Sendable {
        let transport = ProjectionTransportDouble()
        let commits = CommitLog()
        let reports = ReportLog()
        let clock = ManualSleepClock()
        let publisher: DeviceRuntimeIPCProjectionPublisher
        private let collector: Task<Void, Never>

        init() {
            let reports = reports
            let publisher = DeviceRuntimeIPCProjectionPublisher(
                transport: transport, sleepClock: clock, diagnostic: { reports.append($0, $1) })
            let commits = commits
            self.publisher = publisher
            collector = Task {
                for await commit in publisher.commits {
                    commits.append(commit)
                }
            }
        }

        func stop() {
            collector.cancel()
            Task { [clock] in await clock.advanceAll() }
        }

        /// Waits until the publisher has begun `count` sleeps of `duration`; advancing the clock reaches only those begun.
        func waitForSleeps(
            of duration: Duration,
            count: Int,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let begun = await eventuallyHolds(sourceLocation: sourceLocation) { [clock] in
                let durations = await clock.requestedDurations
                return durations.filter { $0 == duration }.count >= count
            }
            try #require(begun, sourceLocation: sourceLocation)
        }

        func publish(
            _ snapshot: DisplaySnapshot,
            generation: EndpointBindingGeneration = DeviceRuntimeIPCProjectionPublisherTests.generation,
            connectionID: UUID? = nil
        ) async -> DisplayProjectionReceipt {
            await publisher.publish(DisplayProjectionEnvelope(
                target: LogicalEndpointID(rawValue: "primary-screen"),
                bindingGeneration: generation,
                connectionID: connectionID,
                snapshot: snapshot))
        }

        /// The transaction written the `index`-th time; read it after it has been written.
        func transactionWritten(
            at index: Int,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> TransactionHeader {
            try await transport.wait(writeCount: index + 1, sourceLocation: sourceLocation)
            return try TransactionHeader(transport.framesWritten(at: index))
        }

        /// Make the transaction written the `index`-th time be handled as a commit.
        func commit(
            at index: Int,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let transaction = try await transactionWritten(at: index, sourceLocation: sourceLocation)
            transport.deliver(
                .committed(version: transaction.targetVersion, digest: transaction.digest, duplicate: false),
                for: transaction)
        }
    }
}
