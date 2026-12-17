import SlashVibeApplication

extension KeymapShortcut {
    /// The shortcut as Settings shows and speaks it: symbols (`⌘↩`), and a lone modifier key with its side worded (`Left ⌘`).
    var label: String {
        guard let key = modifierKey else { return display }
        return key.side == .left ? AppCopy.kmLeftModifier(display) : AppCopy.kmRightModifier(display)
    }
}
