import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

@Suite
struct AXDictationEditObserverTests {
    typealias Baseline = AXDictationEditObserver.Baseline

    struct Row: Sendable {
        let field: String
        let pasted: String
        let caretAtEnd: Bool
        let expectsNil: Bool
        let expectedBefore: String?
        let expectedAfter: String?
    }

    /// Paste placement matrix: duplicated text finds the second run by the caret; without a caret the paste must be unique; unique without a caret still establishes a baseline.
    @Test(arguments: [
        Row(field: "ask Shunade. ask Shunade.", pasted: "ask Shunade.", caretAtEnd: true,
            expectsNil: false, expectedBefore: "ask Shunade. ", expectedAfter: ""),
        Row(field: "hi hi", pasted: "hi", caretAtEnd: false,
            expectsNil: true, expectedBefore: nil, expectedAfter: nil),
        Row(field: "Dear team, ask Shunade today", pasted: "ask Shunade", caretAtEnd: false,
            expectsNil: false, expectedBefore: nil, expectedAfter: nil),
    ])
    func baselineFindsThePasteAtTheCaretOrByUniqueness(_ row: Row) throws {
        let baseline = Baseline(
            field: row.field,
            pasted: row.pasted,
            caret: row.caretAtEnd ? row.field.utf16.count : nil
        )
        if row.expectsNil {
            #expect(baseline == nil)
            return
        }
        let found = try #require(baseline)
        if let before = row.expectedBefore {
            #expect(found.before == before)
        }
        if let after = row.expectedAfter {
            #expect(found.after == after)
            #expect(found.after.isEmpty)
        }
    }

    @Test func recoversTheEditedSpanBetweenTheUntouchedContext() throws {
        let baseline = try #require(Baseline(field: "Dear team, ask Shunade today. Thanks", pasted: "ask Shunade today.", caret: nil))
        #expect(baseline.correctedPastedText(in: "Dear team, ask Sinead today. Thanks") == "ask Sinead today.")
        // Surrounding text was modified and the anchor cannot be found: give up, do not guess.
        #expect(baseline.correctedPastedText(in: "Hello all, ask Sinead today. Cheers") == nil)
    }

    /// `dictionary-auto-learn.md`, "Flow", step 5.
    @Test(.bug(id: "auto-learn-laude", "Letters typed against a letter that was already before the paste reached the word rules without it, learning laude"))
    func handsOverTheWholeWordWhenTheEditIsGluedToLettersBeforeThePaste() throws {
        let before = "\u{6211}\u{5728}\u{7528}C", pasted = "\u{52B3}\u{5FB7}\u{5199}\u{4EE3}\u{7801}"
        let baseline = try #require(Baseline(field: before + pasted, pasted: pasted, caret: (before + pasted).utf16.count))
        #expect(baseline.correction(of: pasted, in: "\u{6211}\u{5728}\u{7528}Claude\u{5199}\u{4EE3}\u{7801}")
            == DictationCorrection(original: "C" + pasted, corrected: "Claude\u{5199}\u{4EE3}\u{7801}"))
        // Not glued: the context stays out.
        #expect(baseline.correction(of: pasted, in: before + "\u{8C46}\u{5305}\u{5199}\u{4EE3}\u{7801}")
            == DictationCorrection(original: pasted, corrected: "\u{8C46}\u{5305}\u{5199}\u{4EE3}\u{7801}"))
    }

    /// Feeds readings to a watch the way the polling loop does, until the watch ends; returns what it hands over.
    func settle(_ baseline: Baseline, pasted: String, readings: [String]) -> DictationCorrection? {
        var watch = AXDictationEditObserver.Watch(baseline: baseline, pasted: pasted)
        for reading in readings {
            guard watch.read(reading) else { break }
        }
        return watch.correction
    }

    /// `dictionary-auto-learn.md`, "Flow", step 4: what the field shows after Return (cleared, a leftover line break, text
    /// where the paste can no longer be found) does not replace the edit read before it.
    @Test(.bug(id: "auto-learn-send-immediately", "Correcting a word and pressing Return right away learned nothing: unchanged or anchorLost"),
          arguments: ["", "\n", " \n", "Reply to Claude"])
    func learnsTheEditWhenTheFieldIsSentRightAfterIt(_ afterSending: String) throws {
        let pasted = "ask Shunade today."
        let baseline = try #require(Baseline(field: "Dear team, " + pasted, pasted: pasted, caret: nil))
        #expect(settle(baseline, pasted: pasted, readings: ["Dear team, ask Sinead today.", afterSending])
            == DictationCorrection(original: pasted, corrected: "ask Sinead today."))
    }

    @Test func aReadingThatLosesThePasteEndsTheWatchWithoutGuessing() throws {
        let pasted = "ask Shunade today."
        let baseline = try #require(Baseline(field: "Dear team, " + pasted + " Thanks", pasted: pasted, caret: nil))
        // The context was edited: nothing after that reading counts, even if the anchors reappear later.
        #expect(settle(baseline, pasted: pasted, readings: ["Hello all, ask Shunade today. Thanks", "Dear team, ask Sinead today. Thanks"]) == nil)
        #expect(settle(baseline, pasted: pasted, readings: ["Dear team, ask Sinead today. Thanks", "Hello all, ask Sineady today. Thanks"])
            == DictationCorrection(original: pasted, corrected: "ask Sinead today."))
    }

    @Test func worksForChineseAndAFieldThatHoldsOnlyThePaste() throws {
        let baseline = try #require(Baseline(field: "\u{628A}\u{8FD9}\u{4E2A}\u{4EA4}\u{7ED9}\u{6597}\u{5B9D}\u{5904}\u{7406}", pasted: "\u{628A}\u{8FD9}\u{4E2A}\u{4EA4}\u{7ED9}\u{6597}\u{5B9D}\u{5904}\u{7406}", caret: 9)) // Chinese dictation text: replace a misrecognized word and correct the pasted text
        #expect(baseline.correctedPastedText(in: "\u{628A}\u{8FD9}\u{4E2A}\u{4EA4}\u{7ED9}\u{8C46}\u{5305}\u{5904}\u{7406}") == "\u{628A}\u{8FD9}\u{4E2A}\u{4EA4}\u{7ED9}\u{8C46}\u{5305}\u{5904}\u{7406}")
    }
}
