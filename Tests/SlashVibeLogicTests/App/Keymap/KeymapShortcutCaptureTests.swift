import Testing
@testable import SlashVibeApplication

@Suite
struct KeymapShortcutCaptureTests {
    typealias Input = KeymapShortcutCapture.Input

    /// Feeds the inputs in order and returns the last outcome that showed something to the user.
    private func record(_ inputs: [Input]) -> KeymapShortcutCapture.Outcome {
        var capture = KeymapShortcutCapture()
        var shown = KeymapShortcutCapture.Outcome.pending
        for input in inputs {
            let outcome = capture.handle(input)
            if outcome != .pending { shown = outcome }
        }
        return shown
    }

    @Test(arguments: [
        ("press and release left Command", [Input.modifiersChanged(keyCode: 55, held: [.command]), .modifiersChanged(keyCode: 55, held: [])], "left_cmd"),
        ("press and release right Option", [.modifiersChanged(keyCode: 61, held: [.option]), .modifiersChanged(keyCode: 61, held: [])], "right_alt"),
        ("press and release right Control", [.modifiersChanged(keyCode: 62, held: [.control]), .modifiersChanged(keyCode: 62, held: [])], "right_ctrl"),
        ("Command held, then Return", [.modifiersChanged(keyCode: 55, held: [.command]), .keyDown(keyCode: 36, modifiers: [.command]),
                                        .modifiersChanged(keyCode: 55, held: [])], "cmd+enter"),
        ("Shift and Command, then K", [.modifiersChanged(keyCode: 56, held: [.shift]), .modifiersChanged(keyCode: 55, held: [.shift, .command]),
                                        .keyDown(keyCode: 40, modifiers: [.shift, .command]),
                                        .modifiersChanged(keyCode: 56, held: [.command]), .modifiersChanged(keyCode: 55, held: [])], "shift+cmd+k"),
        ("fn held for F5", [.modifiersChanged(keyCode: 63, held: [], fnDown: true), .keyDown(keyCode: 96, modifiers: []),
                            .modifiersChanged(keyCode: 63, held: [], fnDown: false)], "f5"),
        ("Esc with Shift", [.keyDown(keyCode: 53, modifiers: [.shift])], "shift+escape"),
    ])
    func keysPressedInTheRecorderCaptureThatShortcut(_ name: String, inputs: [Input], expected: String) {
        #expect(record(inputs) == .captured(KeymapShortcut(expected)!), "\(name)")
    }

    @Test(arguments: [
        ("two modifiers released without a key", [Input.modifiersChanged(keyCode: 55, held: [.command]), .modifiersChanged(keyCode: 56, held: [.command, .shift]),
                                                  .modifiersChanged(keyCode: 56, held: [.command]), .modifiersChanged(keyCode: 55, held: [])]),
        ("both Command keys", [.modifiersChanged(keyCode: 55, held: [.command]), .modifiersChanged(keyCode: 54, held: [.command]),
                               .modifiersChanged(keyCode: 54, held: [.command]), .modifiersChanged(keyCode: 55, held: [])]),
        ("fn alone", [.modifiersChanged(keyCode: 63, held: [], fnDown: true), .modifiersChanged(keyCode: 63, held: [], fnDown: false)]),
        ("Caps Lock", [.modifiersChanged(keyCode: 57, held: [])]),
    ])
    func pressesThatCannotBeSentAreReportedUnsupported(_ name: String, inputs: [Input]) {
        #expect(record(inputs) == .unsupported, "\(name)")
    }

    @Test(.bug(id: "keymap-fn-with-lone-modifier", "fn held with left Command, released without a key, was saved as a lone left Command"),
          arguments: [
        ("fn first", [Input.modifiersChanged(keyCode: 63, held: [], fnDown: true), .modifiersChanged(keyCode: 55, held: [.command], fnDown: true),
                      .modifiersChanged(keyCode: 55, held: [], fnDown: true), .modifiersChanged(keyCode: 63, held: [], fnDown: false)]),
        ("Command first", [.modifiersChanged(keyCode: 55, held: [.command]), .modifiersChanged(keyCode: 63, held: [.command], fnDown: true),
                           .modifiersChanged(keyCode: 55, held: [], fnDown: true), .modifiersChanged(keyCode: 63, held: [], fnDown: false)]),
    ])
    func fnWithALoneModifierIsUnsupportedAndCapturesNothing(_ name: String, inputs: [Input]) {
        var capture = KeymapShortcutCapture()
        let outcomes = inputs.map { capture.handle($0) }
        #expect(!outcomes.contains { if case .captured = $0 { true } else { false } }, "\(name)")
        #expect(outcomes.contains(.unsupported), "\(name)")
    }

    @Test
    func holdingFnForOneKeyThenAnotherShowsNoWarning() {
        var capture = KeymapShortcutCapture()
        let outcomes = [
            Input.modifiersChanged(keyCode: 63, held: [], fnDown: true), .keyDown(keyCode: 96, modifiers: []),
            .modifiersChanged(keyCode: 63, held: [], fnDown: false),
            .modifiersChanged(keyCode: 63, held: [], fnDown: true), .keyDown(keyCode: 97, modifiers: []),
            .modifiersChanged(keyCode: 63, held: [], fnDown: false),
        ].map { capture.handle($0) }
        #expect(!outcomes.contains(.unsupported))
        #expect(outcomes.last(where: { $0 != .pending }) == .captured(KeymapShortcut("f6")!))
    }

    @Test(.bug(id: "keymap-modifiers-released-one-by-one", "A shortcut was captured, then letting go of its modifiers said the key is not supported"),
          arguments: [
        ("fn, Shift and Command for F6, fn released last",
         [Input.modifiersChanged(keyCode: 63, held: [], fnDown: true), .modifiersChanged(keyCode: 56, held: [.shift], fnDown: true),
          .modifiersChanged(keyCode: 55, held: [.shift, .command], fnDown: true), .keyDown(keyCode: 97, modifiers: [.shift, .command]),
          .modifiersChanged(keyCode: 56, held: [.command], fnDown: true), .modifiersChanged(keyCode: 55, held: [], fnDown: true),
          .modifiersChanged(keyCode: 63, held: [], fnDown: false)], "shift+cmd+f6"),
        ("Control, Shift and Command for K",
         [.modifiersChanged(keyCode: 59, held: [.control]), .modifiersChanged(keyCode: 56, held: [.control, .shift]),
          .modifiersChanged(keyCode: 55, held: [.control, .shift, .command]), .keyDown(keyCode: 40, modifiers: [.control, .shift, .command]),
          .modifiersChanged(keyCode: 59, held: [.shift, .command]), .modifiersChanged(keyCode: 56, held: [.command]),
          .modifiersChanged(keyCode: 55, held: [])], "ctrl+shift+cmd+k"),
    ])
    func releasingACapturedShortcutsModifiersOneByOneShowsNoWarning(_ name: String, inputs: [Input], expected: String) {
        var capture = KeymapShortcutCapture()
        let shown = inputs.map { capture.handle($0) }.filter { $0 != .pending }
        #expect(shown == [.captured(KeymapShortcut(expected)!)], "\(name)")
    }

    @Test(.bug(id: "keymap-modifier-held-for-system-key", "Control with a volume key, or Command-F5, was recorded as a lone modifier key"),
          arguments: [
        ("Control for a volume key", [Input.modifiersChanged(keyCode: 59, held: [.control]), .otherKey, .modifiersChanged(keyCode: 59, held: [])]),
        ("Option and Command for zoom", [.modifiersChanged(keyCode: 58, held: [.option]), .modifiersChanged(keyCode: 55, held: [.option, .command]), .otherKey,
                                         .modifiersChanged(keyCode: 58, held: [.command]), .modifiersChanged(keyCode: 55, held: [])]),
        ("fn for a brightness key", [.modifiersChanged(keyCode: 63, held: [], fnDown: true), .otherKey, .modifiersChanged(keyCode: 63, held: [], fnDown: false)]),
    ])
    func modifiersHeldForAKeyLeftToMacOSRecordNothing(_ name: String, inputs: [Input]) {
        #expect(record(inputs) == .pending, "\(name)")
    }

    @Test
    func aModifierStillHeldShowsNothingYet() {
        #expect(record([.modifiersChanged(keyCode: 55, held: [.command])]) == .pending)
    }
}
