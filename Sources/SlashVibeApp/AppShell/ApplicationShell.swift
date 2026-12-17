import SlashVibeDeviceProtocols
import AppKit
import SlashVibeInfrastructure

/// Single owner for SlashVibe process lifecycle and activation policy.
///
/// - **Process** (`running` / `terminating`)
/// - **Activation policy** — only mutated here via `ActivationPolicyController` (window lifecycle)
/// - **Quit** — dismisses transient overlays then terminates
@MainActor
final class ApplicationShell {
    enum Phase {
        case running
        case terminating
    }

    enum PresentationMode: Equatable {
        case menuBarOnly
        case foreground
    }

    private(set) var phase: Phase = .running
    private(set) var presentationMode: PresentationMode = .menuBarOnly

    let homeWindow = HomeWindowOpener()

    private static weak var installed: ApplicationShell?
    static var current: ApplicationShell? { installed }

    private lazy var activationPolicyController = ActivationPolicyController(shell: self)
    private var terminationCleanupCompleted = false

    /// Async cleanup hook before quitting: stop each source + coordinator shutdown, with no disk writes.
    /// Finish the async cleanup first, then initiate the native quit; do not enter terminateLater's nested event loop inside a MainActor Task.
    var onQuit: (@MainActor () async -> Void)?

    init() {
        Self.installed = self
    }

    func finishLaunching() {
        applyActivationPolicy(hasMainWindow: false)
        activationPolicyController.start()
    }

    func applyActivationPolicy(hasMainWindow: Bool) {
        guard phase == .running else { return }

        let desired: PresentationMode = hasMainWindow ? .foreground : .menuBarOnly
        guard presentationMode != desired else { return }
        presentationMode = desired

        switch desired {
        case .menuBarOnly:
            NSApp.setActivationPolicy(.accessory)
        case .foreground:
            NSApp.setActivationPolicy(.regular)
        }
    }

    func quit() {
        guard phase == .running else { return }
        phase = .terminating
        dismissOverlayTransientPresentation()
        Task { @MainActor in
            await onQuit?()
            terminationCleanupCompleted = true
            SlashVibeLog.log("termination cleanup complete", category: .ui)
            NSApp.terminate(nil)
        }
    }

    func shouldTerminateApplication() -> NSApplication.TerminateReply {
        guard !terminationCleanupCompleted else { return .terminateNow }
        // System menu / Apple Events also go through the same cleanup entry; cancel this synchronous quit and re-issue it after cleanup finishes.
        quit()
        return .terminateCancel
    }

    private func dismissOverlayTransientPresentation() {
        for window in NSApp.windows {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .abort)
            }
        }

        for window in NSApp.windows where window.isVisible {
            guard window.isSheet || window.level > .normal else { continue }
            window.close()
        }
    }
}
