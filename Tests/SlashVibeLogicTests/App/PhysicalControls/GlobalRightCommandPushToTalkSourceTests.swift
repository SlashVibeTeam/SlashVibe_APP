import CoreGraphics
import Testing
@testable import SlashVibeInfrastructure

@Suite
struct GlobalRightCommandPushToTalkSourceTests {
    private func rightCommand(down: Bool) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 54, keyDown: down))
        event.type = .flagsChanged
        event.flags = down ? .maskCommand : []
        return event
    }

    private func press(_ source: GlobalRightCommandPushToTalkSource) throws {
        _ = source.handleEventTap(type: .flagsChanged, event: try rightCommand(down: true))
        _ = source.handleEventTap(type: .flagsChanged, event: try rightCommand(down: false))
    }

    /// Recording "Right ⌘" in Settings › Buttons presses the dictation key itself: it must not start dictation.
    @Test
    func rightCommandPressedWhileRecordingAShortcutDoesNotToggleDictation() throws {
        let source = GlobalRightCommandPushToTalkSource()
        source.setPaused(true)
        try press(source)
        #expect(!source.isRecordingToggledOn)
        source.setPaused(false)
        try press(source)
        #expect(source.isRecordingToggledOn)
    }

    /// A device key mapped to right Command posts marked events, which never toggle SlashVibe's own dictation.
    @Test
    func markedRightCommandDoesNotToggleDictation() throws {
        let source = GlobalRightCommandPushToTalkSource()
        let down = try rightCommand(down: true)
        down.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value)
        _ = source.handleEventTap(type: .flagsChanged, event: down)
        #expect(!source.isRecordingToggledOn)
    }
}
