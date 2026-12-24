import AppKit
import SlashVibeDeviceProtocols

enum ConversationScrollWindowChange {
    case moved
    case resized
    case focusChanged
    case destroyed
}

@MainActor
protocol ConversationScrollWindowSubscription: AnyObject {
    func cancel()
}

@MainActor
final class ConversationScrollWindowObserver: ConversationScrollWindowSubscription {
    private var registration: WindowRegistration?
    private let onChange: @MainActor (ConversationScrollWindowChange) -> Void

    init(target: ConversationScrollTarget,
         onChange: @escaping @MainActor (ConversationScrollWindowChange) -> Void) async throws {
        self.onChange = onChange
        let registration = try await ConversationScrollTargetResolver.shared.register(target, owner: self)
        try Task.checkCancellation()
        self.registration = registration
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
    }

    fileprivate func receive(_ notification: String) {
        guard registration != nil else { return }
        switch notification {
        case kAXWindowMovedNotification: onChange(.moved)
        case kAXWindowResizedNotification: onChange(.resized)
        case kAXFocusedWindowChangedNotification: onChange(.focusChanged)
        case kAXUIElementDestroyedNotification: onChange(.destroyed)
        default: break
        }
    }

    func cancel() {
        registration?.removeSource()
        registration = nil
    }

    deinit { registration?.removeSource() }
}

/// Registration finishes before the main run loop takes sole ownership of the observer.
private struct WindowRegistration: @unchecked Sendable {
    let observer: AXObserver

    func removeSource() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}

fileprivate extension ConversationScrollTargetResolver {
    func register(_ target: ConversationScrollTarget, owner: ConversationScrollWindowObserver) throws -> WindowRegistration {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw HostConversationScrollError.permissionMissing }
        var created: AXObserver?
        let result = AXObserverCreate(target.pid, { @Sendable _, _, notification, context in
            guard let context else { return }
            let owner = Unmanaged<ConversationScrollWindowObserver>.fromOpaque(context).takeUnretainedValue()
            let name = notification as String
            // The source is installed only on the main run loop.
            MainActor.assumeIsolated { owner.receive(name) }
        }, &created)
        guard result == .success, let created else {
            throw ProbeError.unavailable("Window observation is unavailable")
        }
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        let context = Unmanaged.passUnretained(owner).toOpaque()
        for (element, notification) in [
            (target.window, kAXWindowMovedNotification),
            (target.window, kAXWindowResizedNotification),
            (app, kAXFocusedWindowChangedNotification)
        ] {
            guard AXObserverAddNotification(created, element, notification as CFString, context) == .success else {
                throw ProbeError.unavailable("Window change notifications are unavailable")
            }
        }
        // Destruction is additionally observed where the target supports it.
        _ = AXObserverAddNotification(created, target.window, kAXUIElementDestroyedNotification as CFString, context)
        return WindowRegistration(observer: created)
    }
}
