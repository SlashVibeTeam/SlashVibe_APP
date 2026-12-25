import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

extension FileKeymapStore: @retroactive KeymapFileStore {}

/// Keymap assembly: `keymap.json` storage, the frontmost app, and actions that do not go through the device router (switch window, open SlashVibe, step strings).
@MainActor
enum KeymapComposition {
    static func makeCoordinator() -> KeymapCoordinator {
        let coordinator = KeymapCoordinator(store: FileKeymapStore()) { message in
            SlashVibeLog.log(message, category: .display, level: .info)
        }
        coordinator.start()
        return coordinator
    }

    static func frontmostApplication() -> String? {
        KeymapStepPerformer.frontmostBundleIdentifier()
    }

    static func actionHandler(voiceCoordinator: VoiceSessionCoordinator) -> @MainActor (KeymapAction) -> Void {
        { action in
            switch action {
            case .builtin(.windowNext):
                voiceCoordinator.routePhysicalControlEvent(PhysicalControlEvent(source: .screen, kind: .switchBoardNext))
            case .builtin(.windowPrevious):
                voiceCoordinator.routePhysicalControlEvent(PhysicalControlEvent(source: .screen, kind: .switchBoardPrevious))
            case .builtin(.openSlashVibe):
                ApplicationShell.current?.homeWindow.requestOpen()
            case .builtin:
                // Speak, confirm, cancel, and undo are handled by the device router and do not reach here.
                break
            case .steps(let steps):
                stepRunner.run(steps)
            }
        }
    }

    /// Step strings execute serially; a new string cancels the old one.
    private static let stepRunner = KeymapStepRunner(
        perform: perform, isAccessibilityTrusted: { AccessibilityPermissionManager.isTrusted() }
    ) { message in
        SlashVibeLog.log(message, category: .display, level: .warning)
    }

    private static func perform(_ step: KeymapStep) async -> String? {
        let outcome: KeymapStepPerformer.Outcome
        switch step {
        case .shortcut(let shortcut) where shortcut.modifierKey != nil:
            outcome = KeymapStepPerformer.pressModifierKey(keyCode: shortcut.keyCode)
        case .shortcut(let shortcut):
            outcome = KeymapStepPerformer.pressShortcut(keyCode: shortcut.keyCode, modifiers: .init(shortcut.modifiers))
        case .text(let text):
            outcome = KeymapStepPerformer.typeText(text)
        case .openApp(let app):
            outcome = await KeymapStepPerformer.openApp(app)
        case .openURL(let url):
            outcome = KeymapStepPerformer.openURL(url)
        case .wait(let seconds):
            do { try await Task.sleep(for: .milliseconds(Int(seconds * 1000))) } catch { return "cancelled during wait" }
            outcome = .done
        case .script(let script):
            return await runScript(script)
        }
        return outcome == .done ? nil : "\(outcome)"
    }

    /// The script runs to completion before the next step; a non-zero exit or timeout returns a reason (written to the step string's warning log), and later steps are not executed.
    private static func runScript(_ script: KeymapScript) async -> String? {
        let language: KeymapScriptRunner.Language
        switch script.language {
        case .applescript: language = .applescript
        case .javascript: language = .javascript
        case .shell: language = .shell
        }
        let outcome = await KeymapScriptRunner.run(script.source, language: language)
        let summary = "\(script.language.rawValue) \(outcome.logSummary)"
        guard case .finished(0, let output) = outcome else { return summary }
        if !output.isEmpty {
            SlashVibeLog.log("keymap \(summary)", category: .display, level: .info)
        }
        return nil
    }
}
