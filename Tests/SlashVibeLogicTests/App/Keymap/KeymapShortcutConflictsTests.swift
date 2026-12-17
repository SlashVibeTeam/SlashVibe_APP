import Testing
@testable import SlashVibeInfrastructure

@Suite
struct KeymapShortcutConflictsTests {
    /// Entries in the shape `CopySymbolicHotKeys` returns them (captured on macOS 27): Carbon modifier masks, fn as 0x20000.
    private static var hotKeys: [[String: Any]] { [
        ["kHISymbolicHotKeyCode": 21, "kHISymbolicHotKeyModifiers": 768, "kHISymbolicHotKeyEnabled": 1],
        ["kHISymbolicHotKeyCode": 49, "kHISymbolicHotKeyModifiers": 256, "kHISymbolicHotKeyEnabled": 0],
        ["kHISymbolicHotKeyCode": 103, "kHISymbolicHotKeyModifiers": 131072, "kHISymbolicHotKeyEnabled": 1],
        ["kHISymbolicHotKeyCode": 55, "kHISymbolicHotKeyModifiers": 0, "kHISymbolicHotKeyEnabled": 1],
    ] }

    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        let keyCode: UInt16
        let modifiers: KeymapStepPerformer.Modifiers
        let isSystemShortcut: Bool
        var testDescription: String { name }
    }

    /// A wrong answer shows the screenshot warning for an ordinary shortcut, or hides it for a real one.
    @Test(arguments: [
        Row(name: "Command-Shift-4 is the screenshot shortcut", keyCode: 21, modifiers: [.command, .shift], isSystemShortcut: true),
        Row(name: "Command-4 is not", keyCode: 21, modifiers: [.command], isSystemShortcut: false),
        Row(name: "an extra modifier makes it another shortcut", keyCode: 21, modifiers: [.command, .shift, .option], isSystemShortcut: false),
        Row(name: "a shortcut the user turned off does not count", keyCode: 49, modifiers: [.command], isSystemShortcut: false),
        Row(name: "F11 matches though the system lists it with fn", keyCode: 103, modifiers: [], isSystemShortcut: true),
        Row(name: "a lone modifier key never matches", keyCode: 55, modifiers: [], isSystemShortcut: false),
    ])
    func systemShortcutsAreRecognized(_ row: Row) {
        #expect(KeymapShortcutConflicts.systemShortcut(keyCode: row.keyCode, modifiers: row.modifiers, in: Self.hotKeys) == row.isSystemShortcut)
    }

    struct OwnerRow: Sendable, CustomTestStringConvertible {
        let name: String
        let keyCode: UInt16
        let modifiers: KeymapStepPerformer.Modifiers
        let owner: KeymapShortcutConflict
        var testDescription: String { name }
    }

    /// A wrong answer tells the user another app takes SlashVibe's own voice input shortcut, or hides that another app does.
    @Test(arguments: [
        OwnerRow(name: "Control-Option-Command-R is SlashVibe's voice input", keyCode: 15, modifiers: [.control, .option, .command],
                 owner: .slashVibeShortcut),
        OwnerRow(name: "Option-Command-R is another app's", keyCode: 15, modifiers: [.option, .command], owner: .otherAppShortcut),
        OwnerRow(name: "Control-Option-Command-T is another app's", keyCode: 17, modifiers: [.control, .option, .command],
                 owner: .otherAppShortcut),
    ])
    func aTakenShortcutIsBlamedOnItsOwner(_ row: OwnerRow) {
        #expect(KeymapShortcutConflicts.registeredConflict(keyCode: row.keyCode, modifiers: row.modifiers) == row.owner)
    }
}
