import Foundation
import Testing
import SlashVibeDeviceProtocols
@testable import SlashVibeDeviceRuntimeCore

// Contract pinned: docs/modules/Device/links/SV-cdc-display-downlink.md "Waiting fields", "Input and navigation"
// and "User actions and results". The vectors are shared with the Screen firmware's own host tests: both ends change them in step.

@Suite
struct WaitingProtocolTests {
    private func vector(_ name: String) throws -> Data {
        let data = try Data(contentsOf: DeviceProtocolFixturePaths.url(named: "waiting-protocol.json"))
        let strings = try JSONDecoder().decode([String: String].self, from: data)
        let digits = Array(try #require(strings[name]))
        return Data(stride(from: 0, to: digits.count, by: 2).compactMap {
            UInt8(String(digits[$0...($0 + 1)]), radix: 16)
        })
    }

    @Test
    func confirmedAnswersAndSkipTakeDifferentActions() throws {
        let answer = try #require(USBUserAction(body: vector("submit_other"))?.interaction)
        #expect(answer.choices == 5 && answer.dictationRound == 9)
        let skipped = try #require(USBUserAction(body: vector("skip"))?.interaction)
        #expect(skipped.kind == .skipQuestion && skipped.waitingID == 501)
        #expect(skipped.choices == nil && skipped.dictationRound == nil)
        #expect(try USBUserAction(body: vector("skip") + Data([1])) == nil)
        #expect(try USBUserAction(body: vector("open"))?.interaction?.waitingID == 501)
        #expect(try USBUserAction(body: vector("previous"))?.interaction?.kind == .previousQuestion)
        let failure = USBUserActionResult(kind: .skipQuestion, operationNumber: 7, taskID: 2, outcome: .failed)
        #expect(try Data([0x28]) + failure.encoded() == vector("skip_failed"))
    }

    @Test
    func locallyOwnedKeysDoNotProduceReturnStopOrOrphanReleases() throws {
        var input = CDCInputState()
        let idle = try #require(USBInputReport(body: Data([0x19, 4, 0, 0, 0, 1, 0, 0, 0])))
        _ = input.consume(idle)
        for key in ["key2", "key3"] {
            let press = try #require(USBInputReport(body: vector(key)))
            #expect(input.consume(press).isEmpty)
            #expect(input.consume(press).isEmpty)
            #expect(input.consume(idle).isEmpty)
        }
        let send = try #require(USBInputReport(body: Data([0x19, 4, 2, 2, 0, 2, 0, 0, 0])))
        #expect(input.consume(send).count == 1)
        #expect(input.consume(idle).count == 1)
    }

    @Test
    func questionAndPositionAreReplacedAndClearedTogether() throws {
        var interaction = TaskCardInteractionSnapshot(
            kind: .waiting, waitingID: 501, question: "Pick?",
            options: [.init(id: 11, label: "A", kind: .normal), .init(id: 12, label: "B", kind: .normal),
                      .init(id: 13, label: "Other", kind: .other)],
            waiting: .init(questionType: .multipleChoice, rightAction: .nextQuestion, allowsPreviousQuestion: true))
        func encode(_ interaction: TaskCardInteractionSnapshot?, _ n: UInt64, _ base: USBSnapshotState?) throws -> USBSnapshotTransaction {
            let card = TaskCardSnapshot(id: "task", providerCode: .codexCLI, title: "Task", boardState: .input,
                                        progressText: "", replyText: "", interaction: interaction, elapsedSeconds: 0)
            let snapshot = DisplaySnapshot(sequence: n, mode: .multiTaskBoard,
                                           taskBoard: TaskBoardSnapshot(cards: [card], selectedCardID: card.id))
            return try #require(try USBSnapshotCodec().makeTransaction(
                snapshot: snapshot, previous: base, snapshotNumber: n, taskCapacity: 32))
        }
        let legacy = try encode(interaction, 103, nil)
        #expect(legacy.resultingState.tasks.values.first?.fields[9] == nil)
        interaction.waiting?.metadata = .init(index: 2, total: 3, canSkip: true, canOpen: true, completingOnMac: false)
        let full = try encode(interaction, 103, nil)
        let fields = try #require(full.resultingState.tasks.values.first?.fields)
        #expect(try fields[8] == vector("field8").dropFirst(3))
        #expect(try fields[9] == vector("field9").dropFirst(3))
        interaction.waiting?.metadata = .init(index: 2, total: 3, canSkip: false, canOpen: true, completingOnMac: true)
        let delta = try encode(interaction, 104, full.resultingState)
        // The Swift codec hashes its card ID, while the firmware fixture uses task 2.
        // Compare the revision and entire TLV sequence after the ID, excluding the trailer.
        let firstField = USBSnapshotTransaction.headerLength + 5 + 8
        #expect(try delta.payload.dropFirst(firstField).dropLast(4) == vector("delta_completing").dropFirst(firstField).dropLast(4))
        let clear = try encode(nil, 105, delta.resultingState)
        #expect(try clear.payload.dropFirst(firstField).dropLast(4) == vector("delta_clear").dropFirst(firstField).dropLast(4))
    }
}
