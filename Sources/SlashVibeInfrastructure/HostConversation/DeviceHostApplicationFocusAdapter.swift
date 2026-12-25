import AppKit
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Screen-specific return behavior; ordinary app focus tracking is unchanged.
@HostConversationActor
public final class DeviceHostApplicationFocusAdapter: HostApplicationFocusPort {
    private var pendingWindowRestore: Task<Void, Never>?

    public nonisolated init() {}

    deinit { pendingWindowRestore?.cancel() }

    public func captureExternalProcessIdentifier(beforeOpening anchor: JumpAnchor) throws(HostApplicationFocusError) -> pid_t {
        pendingWindowRestore?.cancel()
        guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
            throw .applicationUnavailable
        }
        return app.processIdentifier
    }

    public func activate(processIdentifier: pid_t) throws(HostApplicationFocusError) {
        pendingWindowRestore?.cancel()
        guard let app = NSRunningApplication(processIdentifier: processIdentifier), !app.isTerminated else {
            throw .applicationUnavailable
        }
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if foreground == processIdentifier { return }
        if processIdentifier == ProcessInfo.processInfo.processIdentifier {
            // Raising our accessory window requires AppKit. A newer handoff or
            // a user focus change supersedes that request while the UI is busy.
            guard let foreground else { throw .applicationUnavailable }
            pendingWindowRestore = Task { @MainActor in
                guard !Task.isCancelled,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground else { return }
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first { $0.isVisible && $0.canBecomeKey }?.makeKeyAndOrderFront(nil)
            }
        } else if let url = app.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } else if !app.activate() {
            throw .activationFailed
        }
    }
}
