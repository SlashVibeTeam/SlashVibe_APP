import Foundation

/// Reading, writing and watching `keymap.json`. For the implementation see Infrastructure `FileKeymapStore`.
public protocol KeymapFileStore: AnyObject, Sendable {
    var fileURL: URL { get }
    /// Returns nil if the file does not exist.
    func read() throws -> Data?
    func write(_ data: Data) throws
    /// Callback when the file is changed, replaced or deleted outside the App (possibly on any thread, possibly fired repeatedly).
    func startWatching(_ onChange: @escaping @Sendable () -> Void)
    func stopWatching()
}

public struct KeymapSnapshot: Equatable, Sendable {
    public let document: KeymapDocument
    /// Failed to write the file (permissions, disk); does not affect key presses, only prompts in the settings page.
    public var ioError: String?
    /// The file exists but cannot be read (permissions, corruption): key presses use the default mapping and the UI is not allowed to edit, to avoid overwriting the original file.
    public var readError: String?

    public let keymap: Keymap
    public var canEdit: Bool { problem == nil && readError == nil }
    public var issues: [KeymapIssue] { document.issues }
    public var problem: KeymapFileProblem? { document.problem }

    public init(document: KeymapDocument = KeymapDocument(), ioError: String? = nil, readError: String? = nil) {
        self.document = document
        self.keymap = document.keymap
        self.ioError = ioError
        self.readError = readError
    }
}

/// The writer queue owns watcher generations and every edit, including encoding
/// and persistence. Only the last committed snapshot crosses to input or Settings.
public final class KeymapCoordinator: @unchecked Sendable {
    private let writer = DispatchQueue(label: "com.slashvibe.keymap.writer", qos: .userInitiated)
    private let snapshots = EndpointStreamFanout<KeymapSnapshot>(retainsLatest: true)
    public var isLoaded: Bool { snapshots.retainedValue != nil }

    public var snapshot: KeymapSnapshot {
        guard let value = snapshots.retainedValue else {
            preconditionFailure("Keymap input must wait for the initial file read")
        }
        return value
    }

    public var inputMapping: Keymap { snapshot.keymap }

    public func makeSnapshotStream() -> AsyncStream<KeymapSnapshot> {
        snapshots.subscribe(.bufferingNewest(1))
    }

    private var watchID: UUID?
    private var requestedRead: UUID?
    private var reading = false
    private let store: any KeymapFileStore
    private let log: @Sendable (String) -> Void

    public init(store: any KeymapFileStore, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.store = store
        self.log = log
    }

    public var fileURL: URL { store.fileURL }

    public func start() {
        writer.async { [self] in
            let id = UUID()
            watchID = id
            requestedRead = nil
            store.startWatching { [weak self] in
                self?.writer.async { [weak self] in
                    guard let self, self.watchID == id else { return }
                    self.requestedRead = UUID()
                    self.readLatestChange()
                }
            }
            publish(Self.read(store))
        }
    }

    /// The device must never interpret its first action using a temporary default.
    /// Cancellation stops only this waiter. Settings and subsequent starts share the read.
    public func waitUntilLoaded() async {
        if isLoaded { return }
        for await _ in makeSnapshotStream() { return }
    }

    /// Drain accepted writes before quitting. A suspended watcher read cannot
    /// publish after stop or overwrite a save that overtook it.
    public func stop() async {
        await withCheckedContinuation { done in
            writer.async { [self] in
                watchID = nil
                requestedRead = nil
                store.stopWatching()
                done.resume()
            }
        }
    }

    // An atomic save can trigger both file and directory notifications. Keep
    // one read in flight and allow only the newest outstanding edit to publish.
    private func readLatestChange() {
        guard !reading, let id = requestedRead else { return }
        reading = true
        DispatchQueue.global(qos: .utility).async { [weak self, store] in
            let next = Self.read(store)
            self?.writer.async { [weak self] in
                guard let self else { return }
                self.reading = false
                guard id == self.requestedRead else { return self.readLatestChange() }
                self.requestedRead = nil
                self.publish(next)
            }
        }
    }

    private static func read(_ store: any KeymapFileStore) -> KeymapSnapshot {
        do {
            return KeymapSnapshot(document: KeymapFileCodec.decode(try store.read()))
        } catch {
            return KeymapSnapshot(document: KeymapDocument(), readError: String(describing: error))
        }
    }

    private func publish(_ next: KeymapSnapshot) {
        if let error = next.readError { log("keymap read failed: \(error)") }
        if let problem = next.problem { log("keymap file unusable, using defaults: \(problem)") }
        if !next.issues.isEmpty { log("keymap file has \(next.issues.count) skipped rule(s)") }
        if next != snapshots.retainedValue { snapshots.yield(next) }
    }

    /// When the file as a whole cannot be read, do not write from the UI, to avoid overwriting a file the user has not finished editing; "Restore Default Settings" is the exception.
    public var canEdit: Bool { snapshot.canEdit }

    // Enqueue before returning to the caller so rapid UI actions keep their order.
    private func edit(_ change: @escaping @Sendable (inout Keymap) -> Void) {
        writer.async { [self] in
            guard canEdit else { return }
            var keymap = snapshot.keymap
            change(&keymap)
            commit(snapshot.document.replacingBindings(with: keymap))
        }
    }

    public func set(_ action: KeymapAction, for trigger: KeymapTrigger, app: String?) {
        edit { $0.set(action, for: trigger, app: app) }
    }

    /// Report relocation only after the displaced action has actually been saved.
    public func place(_ action: KeymapAction, at trigger: KeymapTrigger, app: String?,
                      didSave: @escaping @Sendable (KeymapBuiltin?, KeymapTrigger?) -> Void) {
        writer.async { [self] in
            guard canEdit else { return }
            var keymap = snapshot.keymap
            let displaced = keymap.displacedCore(by: action, at: trigger, app: app)
            let slot = keymap.place(action, at: trigger, app: app)
            if commit(snapshot.document.replacingBindings(with: keymap)) { didSave(displaced, slot) }
        }
    }

    public func restore(_ trigger: KeymapTrigger, app: String?) {
        edit { $0.restore(trigger, app: app) }
    }

    public func removeCombo(_ trigger: KeymapTrigger) {
        edit { $0.removeCombo(trigger) }
    }

    public func removeApp(_ app: String) {
        edit { $0.removeApp(app) }
    }

    public func restoreDefaults() {
        writer.async { [self] in commit(KeymapDocument()) }
    }

    /// Import the reviewed document, even if the chosen file changed after preview.
    public func importFile(_ document: KeymapDocument) -> KeymapFileProblem? {
        if let problem = document.problem { return problem }
        writer.async { [self] in
            guard canEdit else { return }
            commit(document)
        }
        return nil
    }

    public func previewFile(at url: URL) async throws -> KeymapDocument {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(with: Result { KeymapFileCodec.decode(try Data(contentsOf: url)) })
            }
        }
    }

    public func export(to url: URL) async throws {
        try await withCheckedThrowingContinuation { done in
            writer.async { [self] in
                done.resume(with: Result {
                    guard canEdit else { throw CocoaError(.fileReadCorruptFile) }
                    try KeymapFileCodec.encode(snapshot.document)
                        .write(to: url, options: .atomic)
                })
            }
        }
    }

    @discardableResult
    private func commit(_ document: KeymapDocument) -> Bool {
        do {
            let data = KeymapFileCodec.encode(document)
            try store.write(data)
            requestedRead = nil
            snapshots.yield(KeymapSnapshot(document: KeymapFileCodec.decode(data)))
            return true
        } catch {
            log("keymap write failed: \(error)")
            var next = snapshot
            next.ioError = String(describing: error)
            snapshots.yield(next)
            return false
        }
    }
}
