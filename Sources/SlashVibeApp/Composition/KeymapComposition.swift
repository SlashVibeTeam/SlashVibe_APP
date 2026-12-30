import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

extension FileKeymapStore: @retroactive KeymapFileStore {}

/// Keymap assembly: `keymap.json` storage, the frontmost app, and built-in actions that do not go through the device router.
@MainActor
enum KeymapComposition {
    static func makeCoordinator() -> KeymapCoordinator {
        let coordinator = KeymapCoordinator(store: FileKeymapStore()) { message in
            SlashVibeLog.log(message, category: .display, level: .info)
        }
        coordinator.start()
        return coordinator
    }

    nonisolated static func frontmostApplication() -> String? {
        KeymapStepPerformer.frontmostBundleIdentifier()
    }

    static func builtinHandler(voiceCoordinator: VoiceSessionCoordinator) -> ScreenCoordinator.KeymapHandler {
        { builtin in
            switch builtin {
            case .windowNext:
                voiceCoordinator.routePhysicalControlEvent(PhysicalControlEvent(source: .screen, kind: .switchBoardNext))
            case .windowPrevious:
                voiceCoordinator.routePhysicalControlEvent(PhysicalControlEvent(source: .screen, kind: .switchBoardPrevious))
            case .openSlashVibe:
                ApplicationShell.current?.homeWindow.requestOpen()
            case .sayToggle, .sayHold, .confirm, .cancel, .undo, .none:
                // Speak, confirm, cancel, and undo are handled by the device router and do not reach here.
                break
            }
        }
    }

    static let stepRunner = KeymapStepRunner(
        perform: { await perform($0) }, isAccessibilityTrusted: { AccessibilityPermissionManager.isTrusted() }
    ) { message in
        SlashVibeLog.log(message, category: .display, level: .warning)
    }

    private nonisolated static func perform(_ step: KeymapStep) async -> String? {
        guard !Task.isCancelled else { return "cancelled" }
        let outcome: KeymapStepPerformer.Outcome
        switch step {
        case .wait(let seconds):
            do { try await Task.sleep(for: .milliseconds(Int(seconds * 1000))) } catch { return "cancelled during wait" }
            return nil
        case .script(let script):
            return await runScript(script)
        case .shortcut(let shortcut) where shortcut.modifierKey != nil:
            return await hostAction { KeymapStepPerformer.pressModifierKey(keyCode: shortcut.keyCode) }
        case .shortcut(let shortcut):
            return await hostAction {
                KeymapStepPerformer.pressShortcut(keyCode: shortcut.keyCode, modifiers: .init(shortcut.modifiers))
            }
        case .text(let text):
            outcome = await KeymapStepPerformer.typeText(text)
        case .openApp(let app):
            outcome = await KeymapStepPerformer.openApp(app)
        case .openURL(let url):
            outcome = KeymapStepPerformer.openURL(url)
        }
        return outcome == .done ? nil : "\(outcome)"
    }

    /// An input can be superseded while waiting for the main actor to accept the host action.
    private static func hostAction(_ action: @MainActor () -> KeymapStepPerformer.Outcome) -> String? {
        guard !Task.isCancelled else { return "cancelled" }
        let outcome = action()
        return outcome == .done ? nil : "\(outcome)"
    }

    /// The script runs to completion before the next step; a non-zero exit or timeout returns a reason (written to the step string's warning log), and later steps are not executed.
    private nonisolated static func runScript(_ script: KeymapScript) async -> String? {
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
