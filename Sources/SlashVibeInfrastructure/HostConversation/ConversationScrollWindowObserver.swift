import AppKit
import SlashVibeDeviceProtocols

enum ConversationScrollWindowChange: Sendable {
    case moved
    case resized
    case focusChanged
    case destroyed
}

@HostConversationActor
protocol ConversationScrollWindowSubscription: AnyObject, Sendable {
    func cancel()
}

@HostConversationActor
final class ConversationScrollWindowObserver: ConversationScrollWindowSubscription {
    private var registration: WindowRegistration?
    private let onChange: @HostConversationActor (ConversationScrollWindowChange) -> Void

    init(target: ConversationScrollTarget,
         onChange: @escaping @HostConversationActor (ConversationScrollWindowChange) -> Void) async throws {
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
        case kAXFocusedWindowChangedNotification, kAXApplicationDeactivatedNotification: onChange(.focusChanged)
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

/// AX does not retain its callback context. The subscription owns it until
/// cancellation, then the removal block holds it through the last possible
/// callback on the same run loop. A cancelled subscription ignores late changes.
private final class WindowRegistration: @unchecked Sendable {
    let observer: AXObserver
    private weak var owner: ConversationScrollWindowObserver?

    init(observer: AXObserver, owner: ConversationScrollWindowObserver) {
        self.observer = observer
        self.owner = owner
    }

    func notify(_ name: String) {
        Task { @HostConversationActor [weak owner] in owner?.receive(name) }
    }

    func removeSource() {
        DispatchQueue.main.async {
            withExtendedLifetime(self) {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(self.observer), .commonModes)
            }
        }
    }
}

fileprivate extension ConversationScrollTargetResolver {
    func register(_ target: ConversationScrollTarget, owner: ConversationScrollWindowObserver) throws -> WindowRegistration {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw HostConversationScrollError.permissionMissing }
        var created: AXObserver?
        let result = AXObserverCreate(target.pid, { @Sendable _, _, notification, context in
            guard let context else { return }
            let registration = Unmanaged<WindowRegistration>.fromOpaque(context).takeUnretainedValue()
            registration.notify(notification as String)
        }, &created)
        guard result == .success, let created else {
            throw ProbeError.unavailable("Window observation is unavailable")
        }
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        let registration = WindowRegistration(observer: created, owner: owner)
        let context = Unmanaged.passUnretained(registration).toOpaque()
        for (element, notification) in [
            (target.window, kAXWindowMovedNotification),
            (target.window, kAXWindowResizedNotification),
            (app, kAXFocusedWindowChangedNotification)
        ] {
            guard AXObserverAddNotification(created, element, notification as CFString, context) == .success else {
                throw ProbeError.unavailable("Window change notifications are unavailable")
            }
        }
        // Optional hints. Each frame independently verifies foreground and window identity.
        _ = AXObserverAddNotification(created, app, kAXApplicationDeactivatedNotification as CFString, context)
        _ = AXObserverAddNotification(created, target.window, kAXUIElementDestroyedNotification as CFString, context)
        return registration
    }
}
