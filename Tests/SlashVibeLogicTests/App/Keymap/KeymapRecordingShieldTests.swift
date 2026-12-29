import AppKit
import CoreGraphics
import Testing
@testable import SlashVibeInfrastructure

/// The real tap cannot run here: it needs Accessibility, and a swallowed key would leave the test runner. What the tap
/// callback decides, and what a session installs and restores, are verified without it.
@Suite
struct KeymapRecordingShieldTests {
    typealias Verdict = KeymapRecordingShield.Verdict

    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        var type: CGEventType = .keyDown
        var keyCode: UInt16 = 0
        var flags: CGEventFlags = []
        var marked = false
        var autorepeat = false
        var recorderInFront = true
        var voiceOver = false
        let expected: Verdict
        var testDescription: String { name }
    }

    private static func keyEvent(_ row: Row) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: row.keyCode, keyDown: row.type != .keyUp))
        if row.type == .flagsChanged { event.type = .flagsChanged }
        event.flags = row.flags
        if row.marked { event.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value) }
        if row.autorepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return event
    }

    /// What a key does while the recorder is open: recorded and kept from other apps, recorded and passed on, or left alone.
    @Test(arguments: [
        Row(name: "Command-Shift-4 is recorded and kept from the screenshot shortcut", keyCode: 21, flags: [.maskCommand, .maskShift],
            expected: .swallow(.keyDown(keyCode: 21, modifiers: [.command, .shift]))),
        Row(name: "a bare Esc cancels", keyCode: 53, expected: .swallow(.cancel)),
        Row(name: "Esc with Shift is recorded", keyCode: 53, flags: .maskShift,
            expected: .swallow(.keyDown(keyCode: 53, modifiers: [.shift]))),
        Row(name: "a key release is kept back unrecorded", type: .keyUp, keyCode: 21, expected: .swallow(nil)),
        Row(name: "a held key's repeat is kept back unrecorded", keyCode: 21, autorepeat: true, expected: .swallow(nil)),
        Row(name: "right Command is recorded and passed on", type: .flagsChanged, keyCode: 54, flags: .maskCommand,
            expected: .pass(.modifiersChanged(keyCode: 54, modifiers: [.command], fnDown: false))),
        Row(name: "fn is recorded with its flag", type: .flagsChanged, keyCode: 63, flags: .maskSecondaryFn,
            expected: .pass(.modifiersChanged(keyCode: 63, modifiers: [], fnDown: true))),
        Row(name: "the zoom shortcut Option-Command-8 is left to macOS and reported", keyCode: 28, flags: [.maskAlternate, .maskCommand],
            expected: .pass(.systemKey)),
        Row(name: "a held zoom shortcut's repeat is left to macOS unreported", keyCode: 28, flags: [.maskAlternate, .maskCommand],
            autorepeat: true, expected: .pass(nil)),
        Row(name: "the VoiceOver shortcut Command-F5 is left to macOS, release included", type: .keyUp, keyCode: 96,
            flags: [.maskCommand, .maskSecondaryFn], expected: .pass(nil)),
        Row(name: "Command-8 without Option is recorded", keyCode: 28, flags: .maskCommand,
            expected: .swallow(.keyDown(keyCode: 28, modifiers: [.command]))),
        Row(name: "a key SlashVibe posted passes unrecorded", keyCode: 21, flags: .maskCommand, marked: true, expected: .pass(nil)),
        Row(name: "a key while the recorder is not in front passes unrecorded", keyCode: 21, flags: .maskCommand, recorderInFront: false,
            expected: .pass(nil)),
        Row(name: "a tap timed out is re-enabled", type: .tapDisabledByTimeout, expected: .reenableTap),
        Row(name: "a tap the user disabled ends the shield", type: .tapDisabledByUserInput, expected: .dropShield(.unavailable)),
        Row(name: "VoiceOver wins over a tap timeout", type: .tapDisabledByTimeout, voiceOver: true,
            expected: .dropShield(.voiceOver)),
    ])
    func keysWhileRecordingAreTakenOrPassedOn(_ row: Row) throws {
        let event = try Self.keyEvent(row)
        #expect(KeymapRecordingShield.verdict(type: row.type, event: event, recorderInFront: row.recorderInFront,
                                             voiceOver: row.voiceOver) == row.expected)
    }

    /// Volume, brightness and media keys are system-defined events: shown as unrecordable, never swallowed. A mouse click
    /// arrives as a system-defined event too and says nothing.
    @Test(arguments: [
        (Int16(8), (0x00 << 16) | (0x0A << 8), Verdict.pass(.systemKey)),
        (8, (0x00 << 16) | (0x0B << 8), .pass(nil)),
        (7, 1, .pass(nil)),
    ])
    func systemKeysPassAndAreReportedOnPress(subtype: Int16, data1: Int, expected: Verdict) throws {
        let event = try #require(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: 0, context: nil, subtype: subtype, data1: data1, data2: -1)?.cgEvent)
        let type = try #require(CGEventType(rawValue: KeymapRecordingShield.systemDefinedType))
        #expect(KeymapRecordingShield.verdict(type: type, event: event, recorderInFront: true) == expected)
    }

    /// A key SlashVibe posted comes back to the recorder's local monitor, SlashVibe being in front: if it were not told
    /// apart, a device key or a dictation paste would replace the shortcut the user pressed.
    @Test(arguments: [
        (CGEventType.keyDown, UInt16(8), true),
        (.flagsChanged, 54, true),
        (.keyDown, 8, false),
    ])
    func keysSlashVibePostedAreToldApartInTheLocalMonitor(type: CGEventType, keyCode: UInt16, marked: Bool) throws {
        let row = Row(name: "", type: type, keyCode: keyCode, flags: .maskCommand, marked: marked, expected: .pass(nil))
        let event = try #require(NSEvent(cgEvent: try Self.keyEvent(row)))
        #expect(KeymapRecordingShield.isSlashVibePosted(event) == marked)
    }

    // MARK: - Session lifecycle

    @MainActor
    private final class FakeSystem {
        var trusted = true
        var secureInput = false
        var voiceOver = false
        var refusesTap = false
        var liveTaps = 0
        var tapsInstalled = 0
        var tapsReenabled = 0
        var shortcutsSuspended = 0
        var dictationPaused: [Bool] = []

        var system: KeymapRecordingShield.System {
            KeymapRecordingShield.System(
                isTrusted: { self.trusted },
                isSecureInputOn: { self.secureInput },
                isVoiceOverOn: { self.voiceOver },
                isRecorderInFront: { true },
                suspendSystemShortcuts: {
                    self.shortcutsSuspended += 1
                    return { self.shortcutsSuspended -= 1 }
                },
                installTap: { _ in
                    guard !self.refusesTap else { return nil }
                    self.liveTaps += 1
                    self.tapsInstalled += 1
                    return KeymapRecordingShield.Tap(reenable: { self.tapsReenabled += 1 }, remove: { self.liveTaps -= 1 })
                }
            )
        }

        func makeShield() -> KeymapRecordingShield {
            KeymapRecordingShield(setDictationKeyPaused: { self.dictationPaused.append($0) }, system: system)
        }
    }

    @Test @MainActor
    func endingASessionRemovesTheTapAndRestoresShortcutsAndTheDictationKey() throws {
        let fake = FakeSystem()
        let shield = fake.makeShield()
        var heard: [KeymapRecordingShield.Input] = []
        let session = shield.begin { heard.append($0) }
        #expect(session.mode == .shielded)
        #expect(fake.liveTaps == 1 && fake.shortcutsSuspended == 1 && fake.dictationPaused == [true])
        shield.end(session)
        shield.end(session)
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        #expect(shield.handleTap(type: .keyDown, event: event))
        #expect(shield.handleTap(type: .tapDisabledByTimeout, event: event))
        #expect(heard.isEmpty)
        #expect(fake.liveTaps == 0 && fake.tapsReenabled == 0 && fake.shortcutsSuspended == 0)
        #expect(fake.dictationPaused == [true, false])
    }

    @Test @MainActor
    func aSecondBeginNeverLeavesTwoTapsAndTheFirstRecorderCannotEndTheSecond() {
        let fake = FakeSystem()
        let shield = fake.makeShield()
        let first = shield.begin { _ in }
        let second = shield.begin { _ in }
        #expect(fake.liveTaps == 1 && fake.tapsInstalled == 2 && fake.shortcutsSuspended == 1)
        shield.end(first)
        #expect(fake.liveTaps == 1 && fake.dictationPaused.last == true)
        shield.end(second)
        #expect(fake.liveTaps == 0 && fake.shortcutsSuspended == 0 && fake.dictationPaused.last == false)
    }

    /// Without Accessibility, with VoiceOver or secure input on, or with the tap refused, nothing is left installed,
    /// while right Command still records.
    @Test(arguments: [
        ("no Accessibility", true, false, false, false, KeymapRecordingShield.Mode.needsAccessibility),
        ("VoiceOver on", false, true, false, false, .voiceOver),
        ("secure input on", false, false, true, false, .secureInput),
        ("tap refused", false, false, false, true, .unavailable),
    ])
    @MainActor
    func aSessionThatCannotHoldKeysBackInstallsNothing(_ name: String, untrusted: Bool, voiceOver: Bool, secureInput: Bool,
                                                      refusesTap: Bool, expected: KeymapRecordingShield.Mode) {
        let fake = FakeSystem()
        fake.trusted = !untrusted
        fake.voiceOver = voiceOver
        fake.secureInput = secureInput
        fake.refusesTap = refusesTap
        let shield = fake.makeShield()
        let session = shield.begin { _ in }
        #expect(session.mode == expected, "\(name)")
        #expect(fake.liveTaps == 0 && fake.shortcutsSuspended == 0 && fake.dictationPaused == [true], "\(name)")
        shield.end(session)
        #expect(fake.dictationPaused == [true, false], "\(name)")
    }

    @Test @MainActor
    func aTapTheUserDisabledIsRemovedAndTheRecorderToldWhileTheDictationKeyStaysPaused() throws {
        let fake = FakeSystem()
        let shield = fake.makeShield()
        var heard: [KeymapRecordingShield.Input] = []
        let session = shield.begin { heard.append($0) }
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        #expect(shield.handleTap(type: .tapDisabledByUserInput, event: event))
        #expect(heard == [.shieldLost(.unavailable)])
        #expect(fake.liveTaps == 0 && fake.tapsReenabled == 0 && fake.shortcutsSuspended == 0 && fake.dictationPaused == [true])
        #expect(shield.handleTap(type: .keyDown, event: event))
        #expect(shield.handleTap(type: .tapDisabledByTimeout, event: event))
        #expect(heard == [.shieldLost(.unavailable)])
        #expect(fake.liveTaps == 0 && fake.tapsReenabled == 0 && fake.shortcutsSuspended == 0)
        shield.end(session)
        #expect(fake.liveTaps == 0 && fake.dictationPaused == [true, false])
    }

    @Test(.bug(id: "keymap-voiceover-on-while-recording", "VoiceOver turned on with Command-F5 while recording, then the recorder kept its keys until the popup closed"))
    @MainActor
    func voiceOverTurnedOnWhileRecordingEndsTheShieldAndItsKeysGoOn() throws {
        let fake = FakeSystem()
        let shield = fake.makeShield()
        var heard: [KeymapRecordingShield.Input] = []
        let session = shield.begin { heard.append($0) }
        fake.voiceOver = true
        // VoiceOver's own Control-Option-Right Arrow: before the fix the shield swallowed and recorded it.
        let voKey = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 124, keyDown: true))
        voKey.flags = [.maskControl, .maskAlternate]
        #expect(shield.handleTap(type: .keyDown, event: voKey))
        #expect(heard == [.shieldLost(.voiceOver)])
        #expect(fake.liveTaps == 0 && fake.shortcutsSuspended == 0 && fake.dictationPaused == [true])
        shield.end(session)
        #expect(fake.dictationPaused == [true, false])
    }

    @Test @MainActor
    func aTapThatTimedOutIsReenabledKeepsHoldingKeysAndTellsTheRecorderToStartOver() throws {
        let fake = FakeSystem()
        let shield = fake.makeShield()
        var heard: [KeymapRecordingShield.Input] = []
        _ = shield.begin { heard.append($0) }
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        _ = shield.handleTap(type: .tapDisabledByTimeout, event: event)
        #expect(fake.tapsReenabled == 1 && fake.liveTaps == 1)
        #expect(heard == [.tapResumed])
    }
}
