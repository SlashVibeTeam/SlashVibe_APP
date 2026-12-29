import CoreGraphics
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

@Suite
@MainActor
struct GlobalRightCommandPushToTalkSourceTests {
    private func rightCommand(down: Bool) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 54, keyDown: down))
        event.type = .flagsChanged
        event.flags = down ? .maskCommand : []
        return event
    }

    private func press(_ source: GlobalRightCommandPushToTalkSource) throws {
        source.handleFlagsChanged(try rightCommand(down: true))
        source.handleFlagsChanged(try rightCommand(down: false))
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

    @Test(.bug(id: "command-modifier-release", "The next right Command press could not stop recording"))
    func releasingCommandBeforeShiftAllowsTheNextToggle() async throws {
        let keys = try await emittedKeys { source in
            source.handleFlagsChanged(try rightCommand(down: true))
            let release = try rightCommand(down: false)
            release.flags = .maskShift
            source.handleFlagsChanged(release)
            try press(source)
        }
        #expect(keys == [.toggleDictation, .toggleDictation])
    }

    @Test
    func eachDistinctPressRequestsOneToggle() async throws {
        let keys = try await emittedKeys { source in
            source.handleFlagsChanged(try rightCommand(down: true))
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
            source.handleFlagsChanged(try rightCommand(down: true))
            source.setPaused(false)
            try press(source) // Still held when the recorder closed.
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
            source.handleFlagsChanged(down)
        }
        #expect(keys.isEmpty)
    }
}
