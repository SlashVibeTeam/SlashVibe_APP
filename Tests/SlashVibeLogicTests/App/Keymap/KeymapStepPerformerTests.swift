import CoreGraphics
import Foundation
import Testing
@testable import SlashVibeInfrastructure

@Suite
struct KeymapStepPerformerTests {
    /// A mapped lone modifier reaches apps as the hardware sends it: a flags change down with the modifier and its side bit, then one up with none.
    @Test(arguments: [
        (UInt16(55), CGEventFlags.maskCommand, UInt64(0x08)),
        (54, .maskCommand, 0x10),
        (56, .maskShift, 0x02),
        (60, .maskShift, 0x04),
        (58, .maskAlternate, 0x20),
        (61, .maskAlternate, 0x40),
        (59, .maskControl, 0x01),
        (62, .maskControl, 0x2000),
    ])
    func loneModifierKeyIsSentAsItsOwnPressAndRelease(keyCode: UInt16, modifier: CGEventFlags, sideBit: UInt64) throws {
        let events = try #require(KeymapStepPerformer.modifierKeyEvents(keyCode: keyCode))
        #expect(events == [
            .init(type: .flagsChanged, keyCode: keyCode, flags: [modifier, CGEventFlags(rawValue: sideBit), .maskNonCoalesced]),
            .init(type: .flagsChanged, keyCode: keyCode, flags: .maskNonCoalesced),
        ])
    }

    @Test(arguments: [UInt16(57), 63, 36])
    func keysThatAreNotSideModifiersAreNotSentAsOne(keyCode: UInt16) {
        #expect(KeymapStepPerformer.modifierKeyEvents(keyCode: keyCode) == nil)
    }

    /// A device key's shortcut posted while the recorder is open must not be recorded, and must reach the app.
    @Test
    func postedShortcutCarriesTheMarkerSlashVibeSkips() throws {
        let events = try #require(KeymapStepPerformer.shortcutEvents(keyCode: 21, modifiers: [.command, .shift], source: nil))
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        for event in events {
            #expect(event.getIntegerValueField(.eventSourceUserData) == SyntheticInputMarker.value)
            #expect(event.flags.contains([.maskCommand, .maskShift]))
        }
    }

    @Test
    func unopenableURLIsReportedBySchemeAndHostOnly() throws {
        let url = try #require(URL(string: "https://example.com/PRIVATE-PATH?q=PRIVATE-QUERY"))

        #expect(KeymapStepPerformer.cannotOpenReason(url) == "cannot open URL scheme=https host=example.com")
    }

    @Test
    func missingAppIsReportedWithoutItsName() async {
        #expect(await KeymapStepPerformer.openApp("PRIVATE-MARKER") == .failed("app not found"))
    }
}
