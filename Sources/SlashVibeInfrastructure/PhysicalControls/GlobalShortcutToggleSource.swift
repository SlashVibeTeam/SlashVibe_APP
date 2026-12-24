import Carbon.HIToolbox
import SlashVibeDomain

/// Carbon hotkeys and their application event handlers share the main event loop.
@MainActor
public final class GlobalShortcutToggleSource: PhysicalControlEventSource {
    public nonisolated let events: AsyncStream<PhysicalControlEvent>
    private let continuation: AsyncStream<PhysicalControlEvent>.Continuation
    private let register: (AsyncStream<PhysicalControlEvent>.Continuation) -> (() -> Void)?
    private var unregister: (() -> Void)?

    public convenience init() {
        self.init(register: Self.registerHotKey)
    }

    init(register: @escaping (AsyncStream<PhysicalControlEvent>.Continuation) -> (() -> Void)?) {
        (events, continuation) = AsyncStream.makeStream()
        self.register = register
    }

    public func activate() {
        guard unregister == nil else { return }
        // A preview can end in this same turn. Registration must finish before deactivate can run.
        unregister = register(continuation)
    }

    public func deactivate() {
        unregister?()
        unregister = nil
    }

    isolated deinit {
        deactivate()
        continuation.finish()
    }

    private static let hotKeySignature: OSType = 0x53505348 // "SPSH"
    private static let hotKeyIdentifier: UInt32 = 1

    private final class Handler {
        var output: AsyncStream<PhysicalControlEvent>.Continuation?
    }

    private static func registerHotKey(_ output: AsyncStream<PhysicalControlEvent>.Continuation) -> (() -> Void)? {
        let target = GetApplicationEventTarget()
        let id = EventHotKeyID(signature: hotKeySignature, id: hotKeyIdentifier)
        var key: EventHotKeyRef?
        let status = RegisterEventHotKey(RecordingShortcut.keyCode, RecordingShortcut.modifiers, id, target, 0, &key)
        guard status == noErr, let key else {
            SlashVibeLog.log("failed to register global shortcut status=\(status)", category: .hardware, level: .error)
            return nil
        }

        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var handler: EventHandlerRef?
        let context = Unmanaged.passRetained(Handler())
        let installed = InstallEventHandler(target, hotKeyHandler, 1, &type, context.toOpaque(), &handler)
        guard installed == noErr, let handler else {
            context.release()
            releaseHotKey(key)
            SlashVibeLog.log("failed to install global shortcut handler status=\(installed)", category: .hardware, level: .error)
            return nil
        }
        context.takeUnretainedValue().output = output
        SlashVibeLog.log("global shortcut registered shortcut=\(RecordingShortcut.displayString)", category: .hardware)
        return {
            context.takeUnretainedValue().output = nil
            releaseHotKey(key)
            let removed = RemoveEventHandler(handler)
            guard removed == noErr else {
                // Carbon may still call the context. Leave it inert and valid.
                SlashVibeLog.log("failed to remove global shortcut handler status=\(removed)", category: .hardware, level: .error)
                return
            }
            context.release()
        }
    }

    private static func releaseHotKey(_ key: EventHotKeyRef) {
        let status = UnregisterEventHotKey(key)
        if status != noErr {
            SlashVibeLog.log("failed to unregister global shortcut status=\(status)", category: .hardware, level: .error)
        }
    }

    private static let hotKeyHandler: EventHandlerUPP = { _, event, data in
        guard let event, let data, let output = Unmanaged<Handler>.fromOpaque(data).takeUnretainedValue().output else {
            return OSStatus(eventNotHandledErr)
        }
        var id = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &id
        )
        guard status == noErr else { return status }
        // Other hotkeys on the application event target must reach their own handlers.
        guard id.signature == GlobalShortcutToggleSource.hotKeySignature, id.id == GlobalShortcutToggleSource.hotKeyIdentifier else {
            return OSStatus(eventNotHandledErr)
        }
        output.yield(PhysicalControlEvent(source: .globalShortcut, kind: .toggleDictation))
        return noErr
    }
}
