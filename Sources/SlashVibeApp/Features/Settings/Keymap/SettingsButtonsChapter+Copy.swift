import Foundation
import SlashVibeApplication

extension SettingsButtonsChapter {
    static func title(_ action: KeymapAction) -> String {
        switch action {
        case .builtin(let builtin):
            switch builtin {
            case .sayToggle: AppCopy.kmTalkToggle
            case .sayHold: AppCopy.kmTalkHold
            case .confirm: AppCopy.kmConfirm
            case .cancel: AppCopy.kmCancel
            case .undo: AppCopy.kmUndo
            case .windowNext: AppCopy.kmNextWindow
            case .windowPrevious: AppCopy.kmPrevWindow
            case .openSlashVibe: AppCopy.openSlashVibe
            case .none: AppCopy.kmNone
            }
        case .steps(let steps):
            if steps.count == 1, case .shortcut(let shortcut) = steps[0] {
                shortcut.label
            } else if steps.count == 1, case .script(let script) = steps[0] {
                AppCopy.kmScriptValue(Self.scriptLanguageTitle(script.language))
            } else {
                AppCopy.kmStepsValue(steps.count)
            }
        }
    }

    static func scriptLanguageTitle(_ language: KeymapScript.Language) -> String {
        switch language {
        case .applescript: "AppleScript"
        case .javascript: "JavaScript"
        case .shell: "Shell"
        }
    }

    static func triggerTitle(_ trigger: KeymapTrigger) -> String {
        switch trigger {
        case .single(let key, let press):
            return "\(key.rawValue) \(pressTitle(press))"
        case .combo(let held, let pressed, let press):
            let second = press == .tap ? pressed.rawValue : "\(pressTitle(press)) \(pressed.rawValue)"
            return AppCopy.kmComboTitle(held.rawValue, second)
        }
    }

    static func pressTitle(_ press: KeymapPress) -> String {
        switch press {
        case .tap: AppCopy.press
        case .double: AppCopy.doublePress
        case .hold: AppCopy.hold
        }
    }

    static func iconAsset(_ key: KeymapKey) -> String {
        switch key {
        case .key1: "OnboardingHardwareDictate"
        case .key2: "OnboardingHardwareSend"
        case .key3: "OnboardingHardwareCancel"
        }
    }

    static func coreTitle(_ core: KeymapBuiltin.Core) -> String {
        switch core {
        case .say: AppCopy.kmSay
        case .confirm: AppCopy.kmConfirm
        case .cancel: AppCopy.kmCancel
        case .undo: AppCopy.kmUndo
        }
    }

    /// The parser's raw text goes only to developers; users see only "near line N".
    private static func malformedLine(_ detail: String) -> String {
        if let match = detail.range(of: #"line (\d+)"#, options: .regularExpression),
           let number = Int(detail[match].dropFirst(5)) {
            return L10n.Notices.Keymap.malformedAtLine(number)
        }
        return L10n.Notices.Keymap.malformed
    }

    static func technicalDetail(_ problem: KeymapFileProblem) -> String? {
        if case .malformedJSON(let detail) = problem { return detail }
        return nil
    }

    static func describe(_ problem: KeymapFileProblem) -> String {
        switch problem {
        case .malformedJSON(let detail): Self.malformedLine(detail)
        case .notAKeymap: AppCopy.kmBrokenShape
        case .unsupportedVersion(let version): AppCopy.kmBrokenVersion(version)
        }
    }

    static func describe(_ reason: KeymapIssue.Reason) -> String {
        switch reason {
        case .notAnObject: AppCopy.kmIssueNotObject
        case .missingKey: AppCopy.kmIssueMissingKey
        case .firmwareKey(let key): AppCopy.kmIssueFirmwareKey(key)
        case .unknownKey(let key): AppCopy.kmIssueUnknownKey(key)
        case .unknownPress(let press): AppCopy.kmIssueUnknownPress(press)
        case .comboModifierNotAllowed(let key): AppCopy.kmIssueComboModifier(key)
        case .comboSameKey: AppCopy.kmIssueComboSameKey
        case .missingAction: AppCopy.kmIssueMissingAction
        case .unknownAction(let action): AppCopy.kmIssueUnknownAction(action)
        case .holdOnlyAction: AppCopy.kmIssueHoldOnly
        case .unknownStep(let step): AppCopy.kmIssueUnknownStep(step)
        case .invalidShortcut(let text): AppCopy.kmIssueShortcut(text)
        case .invalidURL(let text): AppCopy.kmIssueURL(text)
        case .invalidWait: AppCopy.kmIssueWait
        case .emptyValue(let name): AppCopy.kmIssueEmpty(name)
        case .scriptTooLong: AppCopy.kmIssueScriptTooLong
        case .invalidApp: AppCopy.kmIssueApp
        case .overridden(let index): AppCopy.kmIssueOverridden(index)
        }
    }
}
