import AppKit
import SwiftUI
import SlashVibeApplication

/// Enter an app shortcut (the notation in the file, e.g. cmd+enter).
/// Setting a shortcut: keys pressed while the popup is up (including modifiers) are intercepted and no longer passed to the app or menus; it is written only when save is clicked.
/// A modifier alone does not count; keys outside `KeymapShortcut.keyCodes` are reported as unsupported.
struct ShortcutRecorder: View {
    @State private var captured: KeymapShortcut?
    @State private var unsupported = false
    @State private var monitor: Any?
    let onSave: (KeymapShortcut) -> Void

    init(initial: KeymapShortcut?, onSave: @escaping (KeymapShortcut) -> Void) {
        _captured = State(initialValue: initial)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text(AppCopy.kmRecordTitle).font(Typography.caption()).foregroundStyle(Theme.Colors.textSecondary)
            Text(captured?.display ?? AppCopy.kmRecordWaiting)
                .font(captured == nil ? Typography.control() : Typography.sectionTitle())
                .foregroundStyle(captured == nil ? Theme.Colors.textMuted : Theme.Colors.textPrimary)
                .frame(width: nightScaled(240), height: nightScaled(56))
                .background(Theme.Colors.nightControl, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .stroke(Theme.Colors.textSecondary, lineWidth: 1))
                .accessibilityLabel(AppCopy.kmRecordTitle)
                .accessibilityValue(captured?.text ?? AppCopy.kmRecordWaiting)
            Text(unsupported ? AppCopy.kmRecordUnsupported : AppCopy.kmRecordHint).font(Typography.micro())
                .foregroundStyle(unsupported ? Theme.Colors.warning : Theme.Colors.textMuted)
            HStack {
                Spacer()
                SVPageButton(title: AppCopy.kmSave, primary: true, disabled: captured == nil, inDialog: true) {
                    if let captured { onSave(captured) }
                }
            }
        }
        .padding(Theme.Spacing.md)
        .onAppear(perform: start)
        .onDisappear(perform: stop)
    }

    private func start() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags
            var modifiers = Set<KeymapShortcut.Modifier>()
            if flags.contains(.control) { modifiers.insert(.control) }
            if flags.contains(.option) { modifiers.insert(.option) }
            if flags.contains(.shift) { modifiers.insert(.shift) }
            if flags.contains(.command) { modifiers.insert(.command) }
            if let shortcut = KeymapShortcut(keyCode: event.keyCode, modifiers: modifiers) {
                captured = shortcut
                unsupported = false
            } else {
                unsupported = true
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
