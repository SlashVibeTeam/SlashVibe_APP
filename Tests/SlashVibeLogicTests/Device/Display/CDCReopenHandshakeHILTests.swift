import Foundation
import Testing
@testable import SlashVibeDomain
@testable import SlashVibeDeviceProtocols
@testable import SlashVibeDeviceRuntimeCore

/// Real-device loop for the stop → start path that RuntimeActivationGate and re-login take:
/// stop the product transport while snapshots are still going out, start it again at once,
/// and count reconnects whose handshake never completes. Run through
/// `Scripts/hardware/cdc_reopen_hil.sh`; the port must be free (quit SlashVibe first).
@Suite(.serialized)
struct CDCReopenHandshakeHILTests {
    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["SLASHVIBE_CDC_REOPEN_HIL_PORT"] != nil,
            "needs an explicit Screen CDC port so regular test runs never take the product port"
        ),
        .bug(id: "screen-hello-unanswered-after-reopen", "Screen stopped answering sys.protocol.hello after the host closed and reopened CDC")
    )
    func restartingWhileSnapshotsAreInFlightKeepsTheHandshakeAnswered() async throws {
        let environment = ProcessInfo.processInfo.environment
        let port = try #require(environment["SLASHVIBE_CDC_REOPEN_HIL_PORT"])
        let cycles = Int(environment["SLASHVIBE_CDC_REOPEN_HIL_CYCLES"] ?? "") ?? 40
        let transport = CDCTransport(serialPath: port)
        let states = CDCStateRecorder(stream: transport.connectionStates)

        for cycle in 1...cycles {
            let readyBefore = states.values.filter { $0.phase == .ready }.count
            let started = ContinuousClock.now
            await transport.start()
            guard await eventuallyHolds("cycle \(cycle) reaches ready", timeout: .seconds(12), {
                states.values.filter { $0.phase == .ready }.count > readyBefore
            }) else {
                let reasons = states.values.compactMap(\.reason).suffix(3)
                print("HIL cycle \(cycle): NOT READY after 12 s; last reasons: \(Array(reasons))")
                break
            }
            let readyAfter = ContinuousClock.now - started
            let generation = try #require(states.latest { $0.phase == .ready }?.bindingGeneration)
            let context = try #require(transport.currentProjectionContext(expectedGeneration: generation))

            let capacity = context.deviceInfo.taskCapacity
            let publishing = Task {
                var snapshotNumber: UInt64 = 0
                while !Task.isCancelled {
                    snapshotNumber += 1
                    guard let transaction = try? Self.transaction(
                        number: snapshotNumber, capacity: capacity
                    ) else { return }
                    _ = await transport.publishProjection(
                        USBSnapshotFragmenter.makeFrames(for: transaction), context: context
                    )
                }
            }
            try await Task.sleep(for: .milliseconds(Int.random(in: 30...1_500)))
            await transport.stop()
            publishing.cancel()
            print("HIL cycle \(cycle): ready after \(readyAfter), stopped mid-stream")
        }

        await transport.stop()
    }

    /// A full board like the onboarding practice cards: several tasks with long replies, ~40 fragments.
    private static func transaction(number: UInt64, capacity: Int) throws -> USBSnapshotTransaction? {
        let cards = (0..<min(6, capacity)).map { index in
            TaskCardSnapshot(
                id: "hil-reopen-\(index)", providerCode: .claudeCode, title: "Task \(index) #\(number)",
                boardState: .run, progressText: "step \(number)",
                replyText: String(repeating: "reply \(number) ", count: 160), elapsedSeconds: Int(number % 600)
            )
        }
        return try USBSnapshotCodec().makeTransaction(
            snapshot: DisplaySnapshot(
                sequence: number, mode: .multiTaskBoard, taskBoard: TaskBoardSnapshot(cards: cards)
            ),
            previous: nil, snapshotNumber: number, taskCapacity: capacity
        )
    }
}
