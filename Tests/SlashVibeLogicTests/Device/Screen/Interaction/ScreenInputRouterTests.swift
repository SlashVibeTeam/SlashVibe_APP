import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeApplication

@Suite
@VoiceCaptureActor
struct ScreenInputRouterTests {
    @VoiceCaptureActor
    private final class Harness {
        var map = Keymap()
        var voice = ScreenInputCommand.Voice.idle(after: nil)
        var process: pid_t? = 42
        var grant = UUID()
        var commands: [ScreenInputCommand] = []
        var actions: [ScreenInputCommand.Action] { commands.map(\.action) }
        let clock = ManualSleepClock()
        let chords: Bool
        private var timestamp: UInt32 = 0
        lazy var router = ScreenInputRouter(clock: clock, supportsChord: chords) { [unowned self] in commands.append($0) }

        init(chords: Bool = false) { self.chords = chords }

        @discardableResult
        func send(_ kind: ScreenPhysicalInputKind, at time: UInt32? = nil) -> ScreenInputEvent {
            timestamp = time ?? timestamp + 10
            let input = ScreenInputEvent(kind: kind, sequence: UInt8(truncatingIfNeeded: timestamp),
                                         sampleMilliseconds: timestamp)
            router.handle(input, context: .init(keymap: map), recording: false) { _ in
                .init(grantID: grant, voice: voice, process: process)
            }
            return input
        }

        func waitForTimer(_ duration: Duration, count: Int = 1) async throws {
            let scheduled = await eventuallyHolds {
                await self.clock.requestedDurations.filter { $0 == duration }.count >= count
            }
            try #require(scheduled)
        }

        func flush(_ duration: Duration, count: Int, timers: Int = 1) async throws {
            try await waitForTimer(duration, count: timers)
            await clock.advanceAll()
            let delivered = await eventuallyHolds { await self.commands.count == count }
            try #require(delivered)
        }
    }

    @Test(arguments: [false, true])
    func physicalKeysRecordSendAndCancel(_ chords: Bool) async throws {
        let keys = Harness(chords: chords)
        let down = keys.send(.key1Down)
        #expect(keys.actions == (chords ? [] : [.speak(down)]))
        let up = keys.send(.key1Up, at: 1510)
        let confirm = keys.send(.key2Down)
        #expect(keys.actions.count == (chords ? 2 : 3))
        keys.send(.key2Up)
        let cancel = keys.send(.key3Down)
        keys.send(.key3Up)
        #expect(keys.actions == [.speak(down), .release(down: down, up: up), .confirm(confirm)])
        try await keys.flush(.milliseconds(350), count: 4)
        #expect(keys.actions.last == .cancel(cancel))
        await keys.clock.advanceAll()
    }

    @Test(arguments: [false, true], [false, true])
    func recordingAndSendChordConsumesSingleKeyActions(_ recordingFirst: Bool, _ recordingReleasedFirst: Bool) async {
        let keys = Harness(chords: true)
        keys.send(recordingFirst ? .key1Down : .key2Down)
        keys.send(recordingFirst ? .key2Down : .key1Down)
        keys.send(recordingFirst ? .key2Down : .key1Down)
        #expect(keys.actions == [.chord(true)])
        keys.send(recordingReleasedFirst ? .key1Up : .key2Up)
        #expect(keys.actions == [.chord(true)])
        keys.send(recordingReleasedFirst ? .key2Up : .key1Up)
        #expect(keys.actions == [.chord(true), .chord(false)])
        await keys.clock.advanceAll()
    }

    @Test(arguments: [true, false])
    func cancelKeySuppressesPendingRecordingAndSend(_ record: Bool) async throws {
        let keys = Harness(chords: true)
        keys.send(record ? .key1Down : .key2Down)
        let cancel = keys.send(.key3Down)
        keys.send(.key3Up)
        keys.send(record ? .key1Up : .key2Up)
        try await keys.flush(.milliseconds(350), count: 1)
        #expect(keys.actions == [.cancel(cancel)])
        await keys.clock.advanceAll()
    }

    @Test
    func deduplicatesButtonsAndBalancesPushToTalkOnReset() {
        let keys = Harness()
        let down = keys.send(.key1Down, at: 1)
        keys.send(.key1Down, at: 1)
        let confirm = keys.send(.key2Down, at: 2)
        keys.send(.key2Down, at: 2)
        keys.router.reset()
        #expect(keys.actions == [.speak(down), .confirm(confirm), .release(down: down, up: nil)])
    }

    @Test
    func aSingleClickWaitsForReleaseAndOnlyFiresOnce() async throws {
        let keys = Harness()
        let down = keys.send(.key3Down)
        keys.send(.key3Down)
        keys.send(.key3Up, at: 5)
        keys.send(.key3Up, at: 30)
        keys.send(.key3Up)
        try await keys.waitForTimer(.milliseconds(350))
        #expect(keys.actions.isEmpty)
        try await keys.flush(.milliseconds(350), count: 1)
        #expect(keys.actions == [.cancel(down)])
    }

    @Test(arguments: [false, true])
    func doubleClickConsumesCancelAndUndoesOnce(_ mapped: Bool) async throws {
        let keys = Harness()
        if mapped { keys.map.set(.builtin(.windowNext), for: .single(.key3, .hold), app: nil) }
        keys.send(.key3Down)
        keys.send(.key3Up)
        try await keys.waitForTimer(.milliseconds(mapped ? 300 : 350))
        keys.send(.key3Down)
        #expect(keys.actions == (mapped ? [.undo] : []))
        keys.send(.key3Up)
        keys.send(.key3Up)
        await keys.clock.advanceAll()
        #expect(keys.actions == [.undo])
    }

    @Test(.bug(id: "voice-cancel-crossed-takes", "A pending click could undo or cancel a new practice recording"),
          arguments: [false, true], [false, true])
    func speakingEndsOlderGesturesEvenBeforeAdmission(_ mapped: Bool, _ held: Bool) async throws {
        let keys = Harness()
        if mapped { keys.map.set(.builtin(.windowNext), for: .single(.key3, .hold), app: nil) }
        keys.send(.key3Down)
        let window = Duration.milliseconds(mapped ? 300 : 350)
        if !held {
            keys.send(.key3Up)
            try await keys.waitForTimer(window)
        }
        let down = keys.send(.key1Down)
        if held { keys.send(.key3Up) }
        let fresh = keys.send(.key3Down)
        keys.send(.key3Up)
        try await keys.flush(window, count: 2, timers: held ? 1 : 2)
        #expect(keys.actions == [.speak(down), .cancel(fresh)])
    }

    @Test
    func aNewRecipientUsesItsOwnMappingDuringThePreviousClickWindow() async throws {
        let keys = Harness()
        keys.map.set(.builtin(.windowNext), for: .single(.key2, .double), app: nil)
        keys.send(.key2Down)
        keys.send(.key2Up)
        try await keys.waitForTimer(.milliseconds(300))
        keys.process = 43
        keys.map = Keymap()
        let confirm = keys.send(.key2Down)
        #expect(keys.actions == [.confirm(confirm)])
        await keys.clock.advanceAll()
    }

    enum Change: CaseIterable, Sendable { case start, nextRecording, settled, process, grant }

    @Test(.bug(id: "voice-cancel-crossed-takes", "An old click could absorb the new recipient's cancel"),
          arguments: Change.allCases, [false, true])
    func clicksForDifferentRecipientsCannotFormAnUndo(_ change: Change, _ mapped: Bool) async throws {
        let keys = Harness()
        if mapped { keys.map.set(.builtin(.windowNext), for: .single(.key3, .hold), app: nil) }
        if change == .nextRecording { keys.voice = .recording(UUID()) }
        keys.send(.key3Down)
        keys.send(.key3Up)
        let window = Duration.milliseconds(mapped ? 300 : 350)
        try await keys.waitForTimer(window)
        switch change {
        case .start, .nextRecording: keys.voice = .recording(UUID())
        case .settled: keys.voice = .idle(after: UUID())
        case .process: keys.process = 43
        case .grant: keys.grant = UUID()
        }
        let second = keys.send(.key3Down)
        keys.send(.key3Up)
        try await keys.flush(window, count: 1, timers: 2)
        #expect(keys.actions == [.cancel(second)])
        #expect(keys.commands.first?.target.voice == keys.voice)
        await keys.clock.advanceAll()
    }

    @Test
    func resetDropsPendingClickAndHeldSendUntilAFreshPress() async throws {
        let keys = Harness(chords: true)
        keys.send(.key3Down)
        keys.send(.key3Up)
        try await keys.waitForTimer(.milliseconds(350))
        keys.send(.key2Down)
        keys.router.reset()
        keys.send(.key3Up)
        keys.send(.key2Up)
        await keys.clock.advanceAll()
        let down = keys.send(.key2Down)
        #expect(keys.actions.isEmpty)
        keys.send(.key2Up)
        #expect(keys.actions == [.confirm(down)])
    }
}
