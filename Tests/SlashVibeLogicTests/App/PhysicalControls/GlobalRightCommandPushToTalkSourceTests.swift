import CoreGraphics
import SlashVibeDomain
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

    private func emittedKeys(_ input: (GlobalRightCommandPushToTalkSource) throws -> Void) async rethrows -> [PhysicalControlEventKind] {
        let events: AsyncStream<PhysicalControlEvent>
        do {
            let source = GlobalRightCommandPushToTalkSource()
            events = source.events
            try input(source)
        }
        var keys: [PhysicalControlEventKind] = []
        for await event in events { keys.append(event.kind) }
        return keys
    }

    @Test
    func eachDistinctPressRequestsOneToggle() async throws {
        let keys = try await emittedKeys { source in
            _ = source.handleEventTap(type: .flagsChanged, event: try rightCommand(down: true))
            try press(source)
            try press(source)
        }
        #expect(keys == [.toggleDictation, .toggleDictation])
    }

    /// Recording "Right ⌘" in Settings › Buttons presses the dictation key itself: it must not start dictation.
    @Test
    func rightCommandPressedWhileRecordingAShortcutDoesNotToggleDictation() async throws {
        let keys = try await emittedKeys { source in
            source.setPaused(true)
            try press(source)
            source.setPaused(false)
            try press(source)
        }
        #expect(keys == [.toggleDictation])
    }

    /// A device key mapped to right Command posts marked events, which never toggle SlashVibe's own dictation.
    @Test
    func markedRightCommandDoesNotToggleDictation() async throws {
        let keys = try await emittedKeys { source in
            let down = try rightCommand(down: true)
            down.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value)
            _ = source.handleEventTap(type: .flagsChanged, event: down)
        }
        #expect(keys.isEmpty)
    }
}
