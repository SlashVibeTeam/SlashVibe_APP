import SlashVibeApplication
import SlashVibeInfrastructure

/// The file's modifier names and the modifiers Infrastructure posts and reads from key events are the same four keys.
extension KeymapStepPerformer.Modifiers {
    init(_ modifiers: Set<KeymapShortcut.Modifier>) {
        self = []
        if modifiers.contains(.command) { insert(.command) }
        if modifiers.contains(.shift) { insert(.shift) }
        if modifiers.contains(.option) { insert(.option) }
        if modifiers.contains(.control) { insert(.control) }
    }

    var shortcutModifiers: Set<KeymapShortcut.Modifier> {
        var result = Set<KeymapShortcut.Modifier>()
        if contains(.command) { result.insert(.command) }
        if contains(.shift) { result.insert(.shift) }
        if contains(.option) { result.insert(.option) }
        if contains(.control) { result.insert(.control) }
        return result
    }
}
