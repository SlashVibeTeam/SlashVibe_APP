import CoreGraphics
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

@Suite
struct GlobalRotaryKeyTestSourceTests {
    private let controlOption: CGEventFlags = [.maskControl, .maskAlternate]

    @Test(arguments: [38, 123, 40, 124] as [CGKeyCode])
    func controlOptionTurnsInTheDirectionOfTheLetterOrArrow(key: CGKeyCode) {
        var keys = GlobalRotaryKeyTestSource.Keystrokes()
        let expected: PhysicalControlEventKind = key == 38 || key == 123 ? .rotaryCounterClockwise : .rotaryClockwise
        #expect(keys.turn(keyCode: key, flags: controlOption, isRepeat: false, at: .now) == expected)
    }

    @Test
    func onlyAcceptedTurnsStartTheSpacingWindow() {
        var keys = GlobalRotaryKeyTestSource.Keystrokes()
        let start = ContinuousClock.now
        for flags: CGEventFlags in [.maskControl, .maskAlternate, controlOption.union(.maskShift),
                                    controlOption.union(.maskCommand), controlOption.union(.maskSecondaryFn)] {
            #expect(keys.turn(keyCode: 38, flags: flags, isRepeat: false, at: start) == nil)
        }
        #expect(keys.turn(keyCode: 0, flags: controlOption, isRepeat: false, at: start) == nil)
        #expect(keys.turn(keyCode: 38, flags: controlOption, isRepeat: true, at: start) == nil)
        #expect(keys.turn(keyCode: 38, flags: controlOption, isRepeat: false, at: start) == .rotaryCounterClockwise)
        #expect(keys.turn(keyCode: 40, flags: controlOption, isRepeat: false, at: start + .milliseconds(219)) == nil)
        #expect(keys.turn(keyCode: 40, flags: controlOption, isRepeat: false, at: start + .milliseconds(220)) == .rotaryClockwise)
    }
}
