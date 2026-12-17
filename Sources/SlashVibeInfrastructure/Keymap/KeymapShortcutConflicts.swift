import Carbon.HIToolbox
import Foundation

/// Where a shortcut posted by a device key would be taken before the app in front sees it.
public enum KeymapShortcutConflict: Equatable, Sendable {
    /// A macOS shortcut (screenshot, Spotlight, Mission Control ...): posted keys pass the same matcher as the keyboard.
    case systemShortcut
    /// Another app registered it as a global Carbon hotkey.
    case otherAppShortcut
    /// SlashVibe's own voice input shortcut (`RecordingShortcut`): the device key would start or stop voice input.
    case slashVibeShortcut
}

/// Looks up the two places a posted shortcut meets before the frontmost app. A lookup that fails is logged and reports
/// no conflict: the warning is advice, and saving never depends on it.
enum KeymapShortcutConflicts {
    @MainActor
    static func find(keyCode: UInt16, modifiers: KeymapStepPerformer.Modifiers) -> KeymapShortcutConflict? {
        if let hotKeys = symbolicHotKeys(), systemShortcut(keyCode: keyCode, modifiers: modifiers, in: hotKeys) {
            return .systemShortcut
        }
        guard isRegistered(keyCode: keyCode, modifiers: modifiers) else { return nil }
        return registeredConflict(keyCode: keyCode, modifiers: modifiers)
    }

    /// Who holds a combination the probe found registered: SlashVibe's own voice input shortcut is registered on the same
    /// application event target, so the probe cannot tell it from another app's and the combination decides.
    static func registeredConflict(keyCode: UInt16, modifiers: KeymapStepPerformer.Modifiers) -> KeymapShortcutConflict {
        let isOwn = UInt32(keyCode) == RecordingShortcut.keyCode && carbonModifiers(modifiers) == RecordingShortcut.modifiers
        return isOwn ? .slashVibeShortcut : .otherAppShortcut
    }

    /// Whether an enabled entry of `CopySymbolicHotKeys` has this key code and these modifiers. A lone modifier key never
    /// matches. The fn bit is left out of the comparison: the keyboard sets it itself on function and arrow keys, where
    /// the system lists its shortcuts with it.
    static func systemShortcut(keyCode: UInt16, modifiers: KeymapStepPerformer.Modifiers,
                               in hotKeys: [[String: Any]]) -> Bool {
        guard KeymapStepPerformer.modifierKeyEvents(keyCode: keyCode) == nil else { return false }
        let wanted = carbonModifiers(modifiers)
        return hotKeys.contains { entry in
            guard (entry[kHISymbolicHotKeyEnabled as String] as? NSNumber)?.boolValue == true,
                  let code = (entry[kHISymbolicHotKeyCode as String] as? NSNumber)?.intValue,
                  let mask = (entry[kHISymbolicHotKeyModifiers as String] as? NSNumber)?.uint32Value else { return false }
            return code == Int(keyCode) && mask & relevantModifierMask == wanted
        }
    }

    /// Carbon `cmdKey | shiftKey | optionKey | controlKey` (`Events.h`, "EventModifiers").
    private static let relevantModifierMask = UInt32(cmdKey | shiftKey | optionKey | controlKey)

    static func carbonModifiers(_ modifiers: KeymapStepPerformer.Modifiers) -> UInt32 {
        var mask: UInt32 = 0
        if modifiers.contains(.command) { mask |= UInt32(cmdKey) }
        if modifiers.contains(.shift) { mask |= UInt32(shiftKey) }
        if modifiers.contains(.option) { mask |= UInt32(optionKey) }
        if modifiers.contains(.control) { mask |= UInt32(controlKey) }
        return mask
    }

    private static func symbolicHotKeys() -> [[String: Any]]? {
        var array: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&array)
        guard status == noErr, let list = array?.takeRetainedValue() as? [[String: Any]] else {
            SlashVibeLog.log("keymap: system shortcut list unavailable status=\(status)", category: .display, level: .warning)
            return nil
        }
        return list
    }

    /// An exclusive registration fails with `eventHotKeyExistsErr` when any hotkey is already registered for the
    /// combination (`CarbonEvents.h`, "kEventHotKeyExclusive"), SlashVibe's own global shortcut included.
    /// Whether this sees other processes' hotkeys is unverified on current macOS: a false answer is no guarantee.
    @MainActor
    private static func isRegistered(keyCode: UInt16, modifiers: KeymapStepPerformer.Modifiers) -> Bool {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), carbonModifiers(modifiers), EventHotKeyID(signature: probeSignature, id: 1),
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        if status == noErr {
            if let ref { UnregisterEventHotKey(ref) }
            return false
        }
        if status != OSStatus(eventHotKeyExistsErr) {
            SlashVibeLog.log("keymap: hotkey probe failed status=\(status)", category: .display, level: .warning)
        }
        return status == OSStatus(eventHotKeyExistsErr)
    }

    /// "SVKP": tells the probe's registration apart from SlashVibe's own hotkeys on the application event target.
    private static let probeSignature: OSType = 0x53564B50
}
