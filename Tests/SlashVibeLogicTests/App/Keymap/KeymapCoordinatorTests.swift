import Foundation
import Testing
@testable import SlashVibeApplication

private final class MemoryKeymapStore: KeymapFileStore, @unchecked Sendable {
    let fileURL = URL(fileURLWithPath: "/tmp/keymap.json")
    var data: Data?
    var writes = 0
    var failWrites = false
    private(set) var wroteOnMain = false
    var onChange: (@Sendable () -> Void)?

    init(_ text: String? = nil) { data = text.map { Data($0.utf8) } }

    func read() throws -> Data? { data }
    func write(_ data: Data) throws {
        if failWrites { throw CocoaError(.fileWriteNoPermission) }
        if Thread.isMainThread { wroteOnMain = true }
        self.data = data
        writes += 1
    }
    func startWatching(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    func stopWatching() { onChange = nil }

    /// Simulates the user changing the file outside the app.
    func externalEdit(_ text: String) { data = Data(text.utf8) }
}

@Suite
@MainActor
struct KeymapCoordinatorTests {
    @Test
    func editingWritesOnlyChangesToTheFile() async throws {
        let store = MemoryKeymapStore()
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        await coordinator.waitUntilLoaded()
        coordinator.set(.builtin(.windowNext), for: .single(.key2, .double), app: nil)
        try #require(await eventuallyHolds { !coordinator.inputMapping.bindings.isEmpty })
        let written = KeymapFileCodec.decode(store.data)
        #expect(written.keymap.bindings == [KeymapBinding(trigger: .single(.key2, .double), action: .builtin(.windowNext))])
        #expect(coordinator.snapshot.keymap == written.keymap)

        coordinator.set(.none, for: .single(.key2, .double), app: nil)
        await coordinator.stop()
        #expect(KeymapFileCodec.decode(store.data).keymap.bindings.isEmpty)
        #expect(!store.wroteOnMain)
    }

    /// Contract: docs/modules/App/permissions.md, the Accessibility row — mappings stay editable, and only the positions
    /// that need the permission when they run (simulated shortcuts, typed text, window switching) are reported for the Settings notice.
    @Test
    func accessibilityDependentMappingsAreEditableAndReported() async throws {
        let store = MemoryKeymapStore()
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        await coordinator.waitUntilLoaded()
        let shortcut = try #require(KeymapShortcut("cmd+c"))
        let url = try #require(URL(string: "https://example.com"))
        coordinator.set(.steps([.shortcut(shortcut)]), for: .single(.key2, .double), app: nil)
        coordinator.set(.builtin(.windowNext), for: .single(.key3, .hold), app: nil)
        coordinator.set(.steps([.openURL(url)]), for: .single(.key1, .double), app: nil)
        coordinator.set(.steps([.openApp("com.example")]), for: .single(.key2, .double), app: "com.example.editor")

        await coordinator.stop()
        let keymap = KeymapFileCodec.decode(store.data).keymap
        #expect(keymap == coordinator.snapshot.keymap)
        #expect(keymap.triggersNeedingAccessibility(app: nil) == [.single(.key3, .hold), .single(.key2, .double)])
        #expect(keymap.triggersNeedingAccessibility(app: "com.example.editor") == [.single(.key3, .hold)])
        #expect(Keymap().triggersNeedingAccessibility(app: nil).isEmpty)
    }

    @Test
    func externalEditReachesInputWhileSettingsCannotRedraw() async throws {
        let store = MemoryKeymapStore()
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        await coordinator.waitUntilLoaded()
        store.externalEdit(#"{"version":1,"bindings":[{"key":"KEY3+KEY1","action":"slashvibe.open"}]}"#)
        let observed = DispatchSemaphore(value: 0)
        let snapshots = coordinator.makeSnapshotStream()
        let reader = Task.detached {
            for await snapshot in snapshots where !snapshot.keymap.bindings.isEmpty {
                observed.signal()
                return
            }
        }
        defer { reader.cancel() }
        store.onChange?()
        #expect(receivedBeforeRedraw(observed))
        await coordinator.stop()
        #expect(coordinator.snapshot.keymap.action(for: .combo(held: .key3, pressed: .key1, press: .tap), app: nil) == .builtin(.openSlashVibe))
    }

    private func receivedBeforeRedraw(_ done: DispatchSemaphore) -> Bool {
        done.wait(timeout: .now() + 2) == .success
    }

    @Test
    func slowStartupDoesNotExposeDefaultsAndCancellingOneWaiterKeepsTheFirstBinding() async throws {
        let file = #"{"version":1,"bindings":[{"key":"KEY2","press":"double","action":"window.next"}]}"#
        let store = WatchedKeymapStore(heldRead: 1, initialFile: file)
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        defer { store.resume.signal() }
        try #require(await eventuallyHolds { store.readingOffMain })
        #expect(!coordinator.isLoaded)
        let cancelled = Task { await coordinator.waitUntilLoaded() }
        cancelled.cancel()
        await cancelled.value
        #expect(!coordinator.isLoaded)
        store.resume.signal()
        await coordinator.waitUntilLoaded()
        #expect(coordinator.inputMapping.action(for: .single(.key2, .double), app: nil) == .builtin(.windowNext))
        await coordinator.stop()
    }

    @Test
    func failedSaveKeepsTheColdStartBindingAndReportsTheError() async {
        let store = MemoryKeymapStore(#"{"version":1,"bindings":[{"key":"KEY2","press":"double","action":"window.next"}]}"#)
        store.failWrites = true
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        await coordinator.waitUntilLoaded()
        let binding = KeymapTrigger.single(.key2, .double)
        let original = coordinator.inputMapping
        #expect(original.action(for: binding, app: nil) == .builtin(.windowNext))
        coordinator.set(.none, for: binding, app: nil)
        await coordinator.stop()
        #expect(coordinator.snapshot.ioError != nil)
        #expect(coordinator.inputMapping == original)
        #expect(store.writes == 0)
    }

    @Test
    func externalEditReachesInputWithoutBlockingSettingsOrUndoingANewerSave() async throws {
        let store = WatchedKeymapStore()
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        await coordinator.waitUntilLoaded()
        defer { store.resume.signal() }
        let binding = KeymapTrigger.single(.key2, .double)
        store.onChange?()
        try #require(await eventuallyHolds { store.readingOffMain })
        coordinator.set(.builtin(.windowNext), for: binding, app: nil)
        try #require(await eventuallyHolds {
            coordinator.inputMapping.action(for: binding, app: nil) == .builtin(.windowNext)
        })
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
    func brokenFileUsesDefaultsAndIsNotOverwrittenByEdits() async {
        let broken = #"{"bindings":[ {"key":"KEY2", }"#
        let store = MemoryKeymapStore(broken)
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        await coordinator.waitUntilLoaded()
        #expect(coordinator.snapshot.problem != nil)
        #expect(coordinator.snapshot.keymap == Keymap())
        #expect(!coordinator.canEdit)
        coordinator.set(.builtin(.windowNext), for: .single(.key2, .double), app: nil)
        await coordinator.stop()
        #expect(store.writes == 0)
        #expect(store.data == Data(broken.utf8))

        coordinator.start()
        await coordinator.waitUntilLoaded()
        coordinator.restoreDefaults()
        await coordinator.stop()
        #expect(store.writes == 1)
        #expect(coordinator.snapshot.problem == nil)
        #expect(KeymapFileCodec.decode(store.data) == KeymapDocument())
    }

    @Test
    func exportFollowsEditsAndImportUsesOnlyWhatWasPreviewed() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let coordinator = KeymapCoordinator(store: MemoryKeymapStore())
        coordinator.start()
        await coordinator.waitUntilLoaded()
        let trigger = KeymapTrigger.single(.key2, .double)
        coordinator.set(.builtin(.windowNext), for: trigger, app: nil)
        try await coordinator.export(to: file)
        let reviewed = try await coordinator.previewFile(at: file)
        try Data("not json".utf8).write(to: file)
        coordinator.restoreDefaults()
        #expect(coordinator.importFile(reviewed) == nil)
        await coordinator.stop()
        #expect(coordinator.inputMapping.action(for: trigger, app: nil) == .builtin(.windowNext))
    }

    @Test
    func importRejectsUnreadableFilesWithoutTouchingTheCurrentOne() async {
        let store = MemoryKeymapStore(#"{"bindings":[{"key":"KEY2","press":"double","action":"window.next"}]}"#)
        let coordinator = KeymapCoordinator(store: store)
        coordinator.start()
        await coordinator.waitUntilLoaded()
        let before = store.data
        guard case .malformedJSON = coordinator.importFile(KeymapFileCodec.decode(Data("not json".utf8))) else {
            Issue.record("expected malformed JSON")
            return
        }
        #expect(store.data == before)
        let imported = KeymapFileCodec.decode(Data(#"{"bindings":[{"key":"KEY3+KEY2","action":"slashvibe.open"}]}"#.utf8))
        #expect(coordinator.importFile(imported) == nil)
        await coordinator.stop()
        #expect(coordinator.snapshot.keymap.action(for: .combo(held: .key3, pressed: .key2, press: .tap), app: nil) == .builtin(.openSlashVibe))
        #expect(coordinator.snapshot.keymap.action(for: .single(.key2, .double), app: nil) == .none)
    }
}

/// The watcher is installed before any notifications. A locked file snapshot may
/// finish reading on a worker after a newer settings write has returned.
private final class WatchedKeymapStore: KeymapFileStore, @unchecked Sendable {
    let fileURL = URL(fileURLWithPath: "/tmp/keymap.json")
    let resume = DispatchSemaphore(value: 0)
    var onChange: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var data: Data?
    private let heldRead: Int

    init(heldRead: Int = 2, initialFile: String? = nil) {
        self.heldRead = heldRead
        self.data = initialFile.map { Data($0.utf8) }
    }

    private var reads = 0
    private var offMain = false
    var readingOffMain: Bool { lock.withLock { offMain } }
    var didReread: Bool { lock.withLock { reads >= 3 } }

    func read() -> Data? {
        let (number, value) = lock.withLock {
            reads += 1
            if reads == heldRead { offMain = !Thread.isMainThread }
            return (reads, data)
        }
        if number == heldRead { _ = resume.wait(timeout: .now() + 3) }
        return value
    }

    func replaceWithEmptyMapping() { lock.withLock { data = nil } }
    func write(_ data: Data) { lock.withLock { self.data = data } }
    func startWatching(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    func stopWatching() { onChange = nil }
}
