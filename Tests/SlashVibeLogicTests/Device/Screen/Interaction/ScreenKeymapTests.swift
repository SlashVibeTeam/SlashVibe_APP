import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeApplication
@testable import SlashVibeDeviceProtocols

@Suite
@VoiceCaptureActor
struct ScreenKeymapTests {
    @VoiceCaptureActor
    private final class Harness {
        var keymap = Keymap()
        var app: String?
        var onDetailPage = false
        var recording = false
        var outputs: [ScreenInputCommand.Action] = []
        let clock = ManualSleepClock()
        private let grant = UUID()
        private lazy var router = ScreenInputRouter(clock: clock) { [unowned self] in outputs.append($0.action) }
        private var timestamp: UInt32 = 0

        func send(_ kind: ScreenPhysicalInputKind, at time: UInt32? = nil) {
            timestamp = time ?? (timestamp &+ 10)
            let input = ScreenInputEvent(kind: kind, sequence: UInt8(truncatingIfNeeded: timestamp),
                                         sampleMilliseconds: timestamp)
            router.handle(input, context: .init(keymap: keymap, app: app, screenOwnsCoreActions: onDetailPage),
                          recording: recording) { _ in
                .init(grantID: grant, voice: .idle(after: nil), process: nil)
            }
        }

        /// Ends all pending decisions (double-click window, long-press threshold).
        func elapse() async {
            for _ in 0..<5 {
                await clock.advanceAll()
                for _ in 0..<10 { await Task.yield() }
            }
        }

        var kinds: [String] {
            outputs.map {
                switch $0 {
                case .speak: "dispatch:pushToTalkPressed"
                case .release: "dispatch:pushToTalkReleased"
                case .confirm: "dispatch:pressSecondary"
                case .cancel: "dispatch:dismissSelected"
                case .chord: "chord"
                case .undo: "undo"
                case .perform(let action): "perform:\(action)"
                }
            }
        }
    }

    /// The three scenarios of "a modifier key yields its own hold/long press".
    enum ModifierStanddown: Sendable {
        case key3Combination
        case key2Combination
        case key3Hold
    }

    @Test
    func doublePressRunsItsActionAndSinglePressWaitsForTheWindow() async {
        let harness = Harness()
        harness.keymap.set(.builtin(.windowNext), for: .single(.key2, .double), app: nil)
        harness.send(.key2Down); harness.send(.key2Up)
        harness.send(.key2Down); harness.send(.key2Up)
        #expect(harness.kinds == ["perform:\(KeymapAction.builtin(.windowNext))"])

        harness.send(.key2Down); harness.send(.key2Up)
        #expect(harness.kinds.count == 1)
        await harness.elapse()
        #expect(harness.kinds.last == "dispatch:pressSecondary")
    }

    @Test(arguments: [ModifierStanddown.key3Combination, .key2Combination, .key3Hold])
    func modifierGivesItsHoldToTheCombinationAndKeepsItsOwnSinglePress(
        _ scenario: ModifierStanddown
    ) async {
        let harness = Harness()
        switch scenario {
        case .key3Combination:
            // KEY3 as a modifier: the chord wins, and KEY3's own single click still takes effect when it is pressed alone.
            harness.keymap.set(.builtin(.openSlashVibe), for: .combo(held: .key3, pressed: .key2, press: .tap), app: nil)
            harness.send(.key3Down)
            harness.send(.key2Down); harness.send(.key2Up)
            harness.send(.key3Up)
            await harness.elapse()
            #expect(harness.kinds == ["perform:\(KeymapAction.builtin(.openSlashVibe))"])

            harness.outputs = []
            harness.send(.key3Down); harness.send(.key3Up)
            await harness.elapse()
            #expect(harness.kinds == ["dispatch:dismissSelected"])
        case .key2Combination:
            // KEY2 as a modifier: its own long press yields to the chord; while held, it waits for another key.
            harness.keymap.set(.builtin(.openSlashVibe), for: .single(.key2, .hold), app: nil)
            harness.keymap.set(.builtin(.windowNext), for: .combo(held: .key2, pressed: .key1, press: .tap), app: nil)
            harness.send(.key2Down)
            await harness.elapse()
            #expect(harness.kinds.isEmpty)
            harness.send(.key1Down); harness.send(.key1Up)
            harness.send(.key2Up)
            await harness.elapse()
            #expect(harness.kinds == ["perform:\(KeymapAction.builtin(.windowNext))"])

            // A lone press of the modifier key is still its own single click (takes effect on release).
            harness.outputs = []
            harness.send(.key2Down); harness.send(.key2Up)
            await harness.elapse()
            #expect(harness.kinds == ["dispatch:pressSecondary"])
        case .key3Hold:
            // When no chord uses KEY3, the long press can be assigned on its own.
            harness.keymap.set(.builtin(.openSlashVibe), for: .single(.key3, .hold), app: nil)
            harness.send(.key3Down)
            await harness.elapse()
            harness.send(.key3Up)
            #expect(harness.kinds == ["perform:\(KeymapAction.builtin(.openSlashVibe))"])
        }
    }

    @Test
    func comboSecondKeyCanBeDoublePressedOrHeld() async {
        let harness = Harness()
        harness.keymap.set(.builtin(.windowNext), for: .combo(held: .key3, pressed: .key1, press: .tap), app: nil)
        harness.keymap.set(.builtin(.windowPrevious), for: .combo(held: .key3, pressed: .key1, press: .double), app: nil)
        harness.keymap.set(.builtin(.openSlashVibe), for: .combo(held: .key3, pressed: .key1, press: .hold), app: nil)
        harness.send(.key3Down)
        harness.send(.key1Down); harness.send(.key1Up)
        harness.send(.key1Down); harness.send(.key1Up)
        harness.send(.key3Up)
        await harness.elapse()
        #expect(harness.kinds == ["perform:\(KeymapAction.builtin(.windowPrevious))"])

        harness.outputs = []
        harness.send(.key3Down)
        harness.send(.key1Down)
        await harness.elapse()
        harness.send(.key1Up); harness.send(.key3Up)
        await harness.elapse()
        #expect(harness.kinds == ["perform:\(KeymapAction.builtin(.openSlashVibe))"])

        harness.outputs = []
        harness.send(.key3Down)
        harness.send(.key1Down); harness.send(.key1Up)
        harness.send(.key3Up)
        await harness.elapse()
        #expect(harness.kinds == ["perform:\(KeymapAction.builtin(.windowNext))"])
    }

    @Test
    func perAppSettingDoesNotReplaceCoreActionsOnTheScreensDetailPage() {
        let harness = Harness()
        let shortcut = KeymapAction.steps([.shortcut(KeymapShortcut("cmd+enter")!)])
        harness.keymap.set(shortcut, for: .single(.key2, .tap), app: "app.cursor")
        harness.app = "app.cursor"
        harness.onDetailPage = true
        harness.send(.key2Down); harness.send(.key2Up)
        #expect(harness.kinds == ["dispatch:pressSecondary"])
        harness.onDetailPage = false
        harness.send(.key2Down); harness.send(.key2Up)
        #expect(harness.kinds.last == "perform:\(shortcut)")
    }

    @Test
    func whileRecordingOnlyTalkConfirmAndCancelRun() {
        let harness = Harness()
        harness.keymap.set(.builtin(.windowNext), for: .single(.key2, .tap), app: nil)
        harness.keymap.set(.builtin(.confirm), for: .single(.key3, .tap), app: nil)
        harness.recording = true
        harness.send(.key2Down); harness.send(.key2Up)
        #expect(harness.kinds.isEmpty)
        harness.send(.key3Down); harness.send(.key3Up)
        #expect(harness.kinds == ["dispatch:pressSecondary"])
    }

    @Test
    func holdToTalkStreamsPressAndRelease() async {
        let harness = Harness()
        harness.keymap.set(.builtin(.windowNext), for: .single(.key1, .double), app: nil)
        harness.send(.key1Down)
        await harness.elapse()
        #expect(harness.kinds == ["dispatch:pushToTalkPressed"])
        harness.send(.key1Up)
        #expect(harness.kinds == ["dispatch:pushToTalkPressed", "dispatch:pushToTalkReleased"])
    }

    @Test(.bug(id: "voice-backlogged-mapped-hold", "A completed hold drained from the reader as a toggle and opened the microphone"))
    func aHoldReleasedBeforeItsTimerCanRunNeverBecomesATap() async {
        let harness = Harness()
        harness.keymap.set(.builtin(.windowNext), for: .single(.key1, .double), app: nil)
        harness.send(.key1Down, at: .max - 199)
        harness.send(.key1Up, at: 200)
        await harness.elapse()
        #expect(harness.outputs.isEmpty)
    }

    @Test
    func movedCoreActionUsesTheOriginalHandling() async {
        let harness = Harness()
        harness.keymap.set(.builtin(.confirm), for: .single(.key1, .tap), app: nil)
        harness.keymap.set(.builtin(.undo), for: .single(.key2, .hold), app: nil)
        harness.send(.key1Down); harness.send(.key1Up)
        #expect(harness.kinds == ["dispatch:pressSecondary"])
        harness.send(.key2Down)
        await harness.elapse()
        harness.send(.key2Up)
        #expect(harness.kinds == ["dispatch:pressSecondary", "undo"])
    }

    @Test
    func perAppMappingFollowsTheFrontmostApp() {
        let harness = Harness()
        let shortcut = KeymapAction.steps([.shortcut(KeymapShortcut("cmd+enter")!)])
        harness.keymap.set(shortcut, for: .single(.key2, .tap), app: "app.cursor")
        harness.app = "app.other"
        harness.send(.key2Down); harness.send(.key2Up)
        #expect(harness.kinds == ["dispatch:pressSecondary"])
        harness.app = "app.cursor"
        harness.send(.key2Down); harness.send(.key2Up)
        #expect(harness.kinds.last == "perform:\(shortcut)")
    }
}
