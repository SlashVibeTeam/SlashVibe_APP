import Foundation
import Testing
@testable import SlashVibeApplication

private final class MemoryKeymapStore: KeymapFileStore, @unchecked Sendable {
    let fileURL = URL(fileURLWithPath: "/tmp/keymap.json")
    var data: Data?
    var writes = 0
    var onChange: (@Sendable () -> Void)?

    init(_ text: String? = nil) { data = text.map { Data($0.utf8) } }

    func read() throws -> Data? { data }
    func write(_ data: Data) throws { self.data = data; writes += 1 }
    func startWatching(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    func stopWatching() { onChange = nil }

    /// Simulates the user changing the file outside the app.
    func externalEdit(_ text: String) { data = Data(text.utf8) }
}

@Suite
@MainActor
struct KeymapCoordinatorTests {
    @Test
    func editingWritesOnlyChangesToTheFile() throws {
        let store = MemoryKeymapStore()
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        coordinator.set(.builtin(.windowNext), for: .single(.key2, .double), app: nil)
        let written = KeymapFileCodec.decode(store.data)
        #expect(written.keymap.bindings == [KeymapBinding(trigger: .single(.key2, .double), action: .builtin(.windowNext))])
        #expect(coordinator.snapshot.keymap == written.keymap)

        coordinator.set(.none, for: .single(.key2, .double), app: nil)
        #expect(KeymapFileCodec.decode(store.data).keymap.bindings.isEmpty)
    }

    /// Contract: docs/modules/App/permissions.md, the Accessibility row — mappings stay editable, and only the positions
    /// that need the permission when they run (simulated shortcuts, typed text, window switching) are reported for the Settings notice.
    @Test
    func accessibilityDependentMappingsAreEditableAndReported() throws {
        let store = MemoryKeymapStore()
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        let shortcut = try #require(KeymapShortcut("cmd+c"))
        let url = try #require(URL(string: "https://example.com"))
        coordinator.set(.steps([.shortcut(shortcut)]), for: .single(.key2, .double), app: nil)
        coordinator.set(.builtin(.windowNext), for: .single(.key3, .hold), app: nil)
        coordinator.set(.steps([.openURL(url)]), for: .single(.key1, .double), app: nil)
        coordinator.set(.steps([.openApp("com.example")]), for: .single(.key2, .double), app: "com.example.editor")

        let keymap = KeymapFileCodec.decode(store.data).keymap
        #expect(keymap == coordinator.snapshot.keymap)
        #expect(keymap.triggersNeedingAccessibility(app: nil) == [.single(.key3, .hold), .single(.key2, .double)])
        #expect(keymap.triggersNeedingAccessibility(app: "com.example.editor") == [.single(.key3, .hold)])
        #expect(Keymap().triggersNeedingAccessibility(app: nil).isEmpty)
    }

    @Test
    func externalEditIsPickedUpOnReload() {
        let store = MemoryKeymapStore()
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        store.externalEdit(#"{"version":1,"bindings":[{"key":"KEY3+KEY1","action":"slashvibe.open"}]}"#)
        coordinator.reload()
        #expect(coordinator.snapshot.keymap.action(for: .combo(held: .key3, pressed: .key1, press: .tap), app: nil) == .builtin(.openSlashVibe))
    }

    @Test
    func externalEditReachesInputWithoutBlockingSettingsOrUndoingANewerSave() async throws {
        let store = WatchedKeymapStore()
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        defer { coordinator.stop() }
        let binding = KeymapTrigger.single(.key2, .double)
        store.onChange?()
        try #require(await eventuallyHolds { store.readingOffMain })
        coordinator.set(.builtin(.windowNext), for: binding, app: nil)
        store.onChange?()
        store.resume.signal()
        try #require(await eventuallyHolds { store.didReread })
        try #require(await eventuallyHolds { coordinator.inputMapping.action(for: binding, app: nil) == .builtin(.windowNext) })
        store.replaceWithEmptyMapping()
        store.onChange?()
        try #require(await eventuallyHolds { coordinator.inputMapping.bindings.isEmpty })
        #expect(coordinator.snapshot.keymap.bindings.isEmpty)
    }

    @Test
    func brokenFileUsesDefaultsAndIsNotOverwrittenByEdits() {
        let broken = #"{"bindings":[ {"key":"KEY2", }"#
        let store = MemoryKeymapStore(broken)
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        #expect(coordinator.snapshot.problem != nil)
        #expect(coordinator.snapshot.keymap == Keymap())
        #expect(!coordinator.canEdit)
        coordinator.set(.builtin(.windowNext), for: .single(.key2, .double), app: nil)
        #expect(store.writes == 0)
        #expect(store.data == Data(broken.utf8))

        coordinator.restoreDefaults()
        #expect(store.writes == 1)
        #expect(coordinator.snapshot.problem == nil)
        #expect(KeymapFileCodec.decode(store.data) == KeymapDocument())
    }

    @Test
    func importRejectsUnreadableFilesWithoutTouchingTheCurrentOne() {
        let store = MemoryKeymapStore(#"{"bindings":[{"key":"KEY2","press":"double","action":"window.next"}]}"#)
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        let before = store.data
        guard case .malformedJSON = coordinator.importFile(Data("not json".utf8)) else {
            Issue.record("expected malformed JSON")
            return
        }
        #expect(store.data == before)
        #expect(coordinator.importFile(Data(#"{"bindings":[{"key":"KEY3+KEY2","action":"slashvibe.open"}]}"#.utf8)) == nil)
        #expect(coordinator.snapshot.keymap.action(for: .combo(held: .key3, pressed: .key2, press: .tap), app: nil) == .builtin(.openSlashVibe))
        #expect(coordinator.snapshot.keymap.action(for: .single(.key2, .double), app: nil) == .none)
    }
}

/// The watcher belongs to the test's main turn. A locked file snapshot may
/// finish reading on a worker after a newer settings write has returned.
private final class WatchedKeymapStore: KeymapFileStore, @unchecked Sendable {
    let fileURL = URL(fileURLWithPath: "/tmp/keymap.json")
    let resume = DispatchSemaphore(value: 0)
    var onChange: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var data: Data?
    private var reads = 0
    private var offMain = false
    var readingOffMain: Bool { lock.withLock { offMain } }
    var didReread: Bool { lock.withLock { reads >= 3 } }

    func read() -> Data? {
        let (number, value) = lock.withLock {
            reads += 1
            if reads == 2 { offMain = !Thread.isMainThread }
            return (reads, data)
        }
        if number == 2 { _ = resume.wait(timeout: .now() + 3) }
        return value
    }

    func replaceWithEmptyMapping() { lock.withLock { data = nil } }
    func write(_ data: Data) { lock.withLock { self.data = data } }
    func startWatching(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    func stopWatching() { onChange = nil }
}
