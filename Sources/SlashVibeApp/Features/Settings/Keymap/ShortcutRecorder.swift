import AppKit
import SwiftUI
import SlashVibeApplication
import SlashVibeInfrastructure

/// Enter an app shortcut (the notation in the file, e.g. cmd+enter, or a lone left_cmd).
/// While the popup is up, `KeymapRecordingShield` hands keys over before other apps' shortcuts and the system's can take them;
/// the line under the shortcut says when it cannot. Keys that still reach SlashVibe (no Accessibility, secure input) are
/// recorded through the local monitor, so each key is recorded by whichever source saw it, through one `KeymapShortcutCapture`.
/// Key downs, SlashVibe's own posted ones included, are not passed to the app or menus; the shortcut is written only when
/// save is clicked.
/// Modifier changes pass through so AppKit's modifier state stays right. A bare Esc cancels; Esc with a modifier is recorded.
struct ShortcutRecorder: View {
    /// What the last key press needs to tell the user, under the line that explains the mode.
    private enum Note {
        case unsupported, systemKey
    }

    @State private var captured: KeymapShortcut?
    @State private var note: Note?
    /// Where a device key posting `captured` would be taken first: a warning that never blocks saving. Set only when a
    /// shortcut is captured, so a later unrecordable key cannot hide it; lone modifier keys have none.
    @State private var conflict: KeymapShortcutConflict?
    /// The window that was key when recording started; the recorder cancels when it stops being key (minimized included).
    @State private var recorderWindow: ObjectIdentifier?
    /// The session's mode, until the shield is lost while recording.
    @State private var mode: KeymapRecordingShield.Mode?
    @State private var capture = KeymapShortcutCapture()
    private let recording: Recording
    private let openSettings: () -> Void
    /// Closes the popup without saving.
    private let cancel: () -> Void
    private let onSave: (KeymapShortcut) -> Void

    /// The popup's full width, which the menu layer uses to place it.
    static var width: CGFloat { nightScaled(240) + Theme.Spacing.md * 2 + nightScaled(6) * 2 }

    /// Shows the recorder on the menu layer below `frame`; `onSave` runs once the popup is closed. Recording ends the
    /// moment the layer takes the popup down, whatever took it down.
    @discardableResult
    static func present(on host: SVMenuHost, below frame: CGRect, initial: KeymapShortcut?, shield: KeymapRecordingShield,
                        openSettings: @escaping () -> Void, onSave: @escaping (KeymapShortcut) -> Void) -> UUID {
        let recording = Recording(shield: shield)
        return host.present(anchor: frame, width: width, edge: .leading, label: AppCopy.kmRecordTitle,
                            onDismiss: { recording.end() }) { dismiss in
            ShortcutRecorder(initial: initial, recording: recording, openSettings: openSettings, cancel: dismiss) { shortcut in
                dismiss()
                onSave(shortcut)
            }
        }
    }

    private init(initial: KeymapShortcut?, recording: Recording, openSettings: @escaping () -> Void,
                 cancel: @escaping () -> Void, onSave: @escaping (KeymapShortcut) -> Void) {
        _captured = State(initialValue: initial)
        self.recording = recording
        self.openSettings = openSettings
        self.cancel = cancel
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text(AppCopy.kmRecordTitle).font(Typography.caption()).foregroundStyle(Theme.Colors.textSecondary)
            Text(captured?.label ?? AppCopy.kmRecordWaiting)
                .font(captured == nil ? Typography.control() : Typography.sectionTitle())
                .foregroundStyle(captured == nil ? Theme.Colors.textMuted : Theme.Colors.textPrimary)
                .frame(width: nightScaled(240), height: nightScaled(56))
                .background(Theme.Colors.nightControl, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .stroke(Theme.Colors.textSecondary, lineWidth: 1))
                .accessibilityLabel(AppCopy.kmRecordTitle)
                .accessibilityValue(captured?.label ?? AppCopy.kmRecordWaiting)
            if let mode {
                Text(Self.text(mode)).font(Typography.micro())
                    .foregroundStyle(mode == .shielded ? Theme.Colors.textMuted : Theme.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if mode == .needsAccessibility {
                    SVLink(title: CreatorCopy.openSystemSettings, action: openSettings)
                }
            }
            if let note { warningLine(Self.text(note)) }
            if let conflict { warningLine(Self.text(conflict)) }
            HStack {
                Spacer()
                SVPageButton(title: AppCopy.kmSave, primary: true, disabled: captured == nil, inDialog: true) {
                    if let captured { onSave(captured) }
                }
            }
        }
        .padding(Theme.Spacing.md)
        .frame(width: nightScaled(240) + Theme.Spacing.md * 2)
        .padding(nightScaled(6))
        .floatingSurface(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .onAppear(perform: start)
        .onDisappear(perform: stop)
        // Keys pressed elsewhere never reach the recorder, while the paused dictation key would stay dead there: leaving
        // SlashVibe cancels like a click outside. So do minimizing its window and moving to another Space, which keep
        // SlashVibe active with no recorder on screen. The shield's tap goes with each.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if let window = notification.object as? NSWindow, ObjectIdentifier(window) == recorderWindow { cancel() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)) { _ in
            cancel()
        }
    }

    private func warningLine(_ text: String) -> some View {
        Text(text).font(Typography.micro()).foregroundStyle(Theme.Colors.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func text(_ mode: KeymapRecordingShield.Mode) -> String {
        switch mode {
        case .shielded: AppCopy.kmRecordShielded
        case .needsAccessibility: AppCopy.kmRecordNeedsAccessibility
        case .voiceOver: AppCopy.kmRecordVoiceOver
        case .secureInput: AppCopy.kmRecordSecureInput
        case .unavailable: AppCopy.kmRecordUnavailable
        }
    }

    private static func text(_ note: Note) -> String {
        switch note {
        case .unsupported: AppCopy.kmRecordUnsupported
        case .systemKey: AppCopy.kmRecordSystemKey
        }
    }

    private static func text(_ conflict: KeymapShortcutConflict) -> String {
        switch conflict {
        case .systemShortcut: AppCopy.kmRecordSystemShortcut
        case .otherAppShortcut: AppCopy.kmRecordTakenElsewhere
        case .slashVibeShortcut: AppCopy.kmRecordSlashVibeShortcut
        }
    }

    private func start() {
        recorderWindow = NSApp.keyWindow.map(ObjectIdentifier.init)
        mode = recording.start(onInput: { input in receive(input) }, onEvent: { event in consume(event) },
                               onClickElsewhere: { cancel() })
    }

    private func receive(_ input: KeymapRecordingShield.Input) {
        switch input {
        case .keyDown(let keyCode, let modifiers):
            record(.keyDown(keyCode: keyCode, modifiers: modifiers.shortcutModifiers))
        case .modifiersChanged(let keyCode, let modifiers, let fnDown):
            record(.modifiersChanged(keyCode: keyCode, held: modifiers.shortcutModifiers, fnDown: fnDown))
        case .cancel:
            cancel()
        case .systemKey:
            record(.otherKey)
            note = .systemKey
        case .shieldLost(let reason):
            mode = reason
        case .tapResumed:
            capture = KeymapShortcutCapture()
        }
    }

    /// Returns whether the event is taken: key downs are, modifier changes pass on so AppKit's modifier state stays right.
    /// Key downs arrive here only when the shield did not take them first (no shield, or secure input turned on meanwhile),
    /// or when SlashVibe posted them itself (a device key, a voice input paste). Those are taken unrecorded: a device key
    /// mapped to cmd+w or cmd+q would otherwise run SlashVibe's own menu item in the middle of recording.
    private func consume(_ event: NSEvent) -> Bool {
        if KeymapRecordingShield.isSlashVibePosted(event) { return event.type == .keyDown }
        // Whichever local monitor AppKit runs first, a bare Esc closes the popup instead of being recorded.
        if SVModalEscapeRouter.shared.consumes(event) { return true }
        let isKeyDown = event.type == .keyDown
        // The shield already handed this modifier change over, in order with the key downs it took.
        if !isKeyDown, mode == .shielded { return false }
        if isKeyDown, event.isARepeat { return true }
        let modifiers = KeymapRecordingShield.modifiers(event).shortcutModifiers
        record(isKeyDown ? .keyDown(keyCode: event.keyCode, modifiers: modifiers)
                         : .modifiersChanged(keyCode: event.keyCode, held: modifiers,
                                             fnDown: event.modifierFlags.contains(.function)))
        return isKeyDown
    }

    private func record(_ input: KeymapShortcutCapture.Input) {
        switch capture.handle(input) {
        case .pending: break
        case .captured(let shortcut):
            captured = shortcut
            note = nil
            conflict = shortcut.modifierKey == nil
                ? recording.shield.conflict(keyCode: shortcut.keyCode, modifiers: .init(shortcut.modifiers)) : nil
        case .unsupported:
            note = .unsupported
        }
    }

    private func stop() {
        recording.end()
        recorderWindow = nil
    }
}

extension ShortcutRecorder {
    /// The shield session and the local monitor of one popup. The menu layer ends it as it takes the popup down: the view's
    /// `onDisappear` comes only after the removal animation, and in a hidden window perhaps not until it is shown again,
    /// while the tap would keep taking keys and the dictation key would stay paused everywhere.
    @MainActor
    final class Recording {
        let shield: KeymapRecordingShield
        private var session: KeymapRecordingShield.Session?
        private var monitor: Any?
        private var clickMonitor: Any?
        private var ended = false

        init(shield: KeymapRecordingShield) {
            self.shield = shield
        }

        /// Returns the session's mode, or nil when the popup was taken down before it appeared: nothing is started then.
        /// `onClickElsewhere` runs on a click in another app, a menu bar extra included: a panel such as Spotlight's can
        /// take the keyboard without SlashVibe resigning active, and the shield must not keep the keys typed into it.
        func start(onInput: @escaping @MainActor (KeymapRecordingShield.Input) -> Void,
                   onEvent: @escaping @MainActor (NSEvent) -> Bool,
                   onClickElsewhere: @escaping @MainActor () -> Void) -> KeymapRecordingShield.Mode? {
            guard !ended, session == nil else { return session?.mode }
            let session = shield.begin(onInput: onInput)
            self.session = session
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
                let consumed = MainActor.assumeIsolated { onEvent(event) }
                return consumed ? nil : event
            }
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { _ in
                MainActor.assumeIsolated { onClickElsewhere() }
            }
            return session.mode
        }

        /// Idempotent: the layer's dismissal ends it first, the view's disappearance again.
        func end() {
            ended = true
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = nil
            if let session { shield.end(session) }
            session = nil
        }
    }
}
