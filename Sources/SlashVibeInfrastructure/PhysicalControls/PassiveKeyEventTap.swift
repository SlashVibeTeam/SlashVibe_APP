import ApplicationServices
import Foundation

/// A listen-only session tap and its permission retry both live on the main run loop.
/// A key recorder can suppress input and has its own, shorter lifetime.
@MainActor
final class PassiveKeyEventTap {
    private let install: () -> (() -> Void)?
    private let schedule: (Timer) -> Void
    private var remove: (() -> Void)?
    private var retry: Timer?

    convenience init(_ type: CGEventType, receive: @escaping (CGEvent) -> Void) {
        self.init(install: { Self.listen(type, receive: receive) },
                  schedule: { RunLoop.current.add($0, forMode: .default) })
    }

    init(install: @escaping () -> (() -> Void)?, schedule: @escaping (Timer) -> Void) {
        self.install = install
        self.schedule = schedule
    }

    func activate() {
        guard remove == nil else { return }
        if let remove = install() {
            self.remove = remove
            cancelRetry()
        } else if retry == nil {
            let timer = Timer(fire: Date(timeIntervalSinceNow: 2), interval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.activate() }
            }
            retry = timer
            schedule(timer)
        }
    }

    func deactivate() {
        cancelRetry()
        remove?()
        remove = nil
    }

    isolated deinit { deactivate() }

    private func cancelRetry() {
        retry?.invalidate()
        retry = nil
    }

    private final class Listener {
        let type: CGEventType
        let receive: (CGEvent) -> Void
        var port: CFMachPort?

        init(_ type: CGEventType, receive: @escaping (CGEvent) -> Void) {
            self.type = type
            self.receive = receive
        }
    }

    private static func listen(_ type: CGEventType, receive: @escaping (CGEvent) -> Void) -> (() -> Void)? {
        guard AXIsProcessTrusted() else { return nil }
        let listener = Listener(type, receive: receive)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(1) << type.rawValue, callback: callback,
            userInfo: Unmanaged.passUnretained(listener).toOpaque()
        ) else {
            SlashVibeLog.log("failed to create keyboard tap type=\(type.rawValue)", category: .hardware, level: .error)
            return nil
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            SlashVibeLog.log("failed to create keyboard tap run loop source type=\(type.rawValue)", category: .hardware, level: .error)
            return nil
        }
        listener.port = port
        let loop = CFRunLoopGetMain()
        CFRunLoopAddSource(loop, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return {
            // The C callback borrows the listener until its port is invalidated.
            CFRunLoopRemoveSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            listener.port = nil
        }
    }

    private static let callback: CGEventTapCallBack = { _, type, event, data in
        if let data {
            let listener = Unmanaged<Listener>.fromOpaque(data).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = listener.port { CGEvent.tapEnable(tap: port, enable: true) }
            } else if type == listener.type {
                listener.receive(event)
            }
        }
        return Unmanaged.passUnretained(event)
    }
}
