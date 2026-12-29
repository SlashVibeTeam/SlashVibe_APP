import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// One shortcut-recording session: while the Buttons page's recorder is open, keys go to the recorder before any other
/// app's event tap, Carbon hotkey or system shortcut can take them, and SlashVibe's own right Command dictation key is paused.
///
/// Holding keys back needs Accessibility, VoiceOver off and no secure input anywhere; without them `begin` says why (`Mode`) and installs
/// nothing, and the recorder's local monitor records whatever still reaches SlashVibe. Keys it holds back are an active
/// tap at the HID tap point, inserted at the head, together with `PushSymbolicHotKeyMode(kHIHotKeyModeAllDisabled)`
/// (`HIToolbox/CarbonEvents.h`, "PushSymbolicHotKeyMode"), the documented switch for a key recorder.
///
/// Composition owns one instance for the app's lifetime: the tap holds an unretained pointer to it, and `end` removes the
/// tap before the recorder leaves the screen.
@MainActor
public final class KeymapRecordingShield {
    public enum Mode: Equatable, Sendable {
        /// Keys reach the recorder before other apps' shortcuts and the system's.
        case shielded
        /// Not trusted for Accessibility: other apps' shortcuts may take keys first.
        case needsAccessibility
        /// VoiceOver is on: a head tap at the HID point would take VoiceOver's own keys before it, so none is installed.
        case voiceOver
        /// Some app has secure event input on, which keeps key downs from every tap (`CarbonEventsCore.h`, "EnableSecureEventInput").
        case secureInput
        /// The system refused the tap, or it was disabled from outside.
        case unavailable

        static func restriction(trusted: Bool, voiceOver: Bool, secureInput: Bool) -> Self? {
            if !trusted { return .needsAccessibility }
            if voiceOver { return .voiceOver }
            return secureInput ? .secureInput : nil
        }
    }

    /// What the recorder hears from the shield.
    public enum Input: Equatable, Sendable {
        case keyDown(keyCode: UInt16, modifiers: KeymapStepPerformer.Modifiers)
        /// `modifiers` are the ones down after the change; `fnDown` whether fn is.
        case modifiersChanged(keyCode: UInt16, modifiers: KeymapStepPerformer.Modifiers, fnDown: Bool)
        /// A bare Esc: the popup closes without saving.
        case cancel
        /// A key left to macOS went down: power, brightness, volume or a media key, which it handles before any key event
        /// exists, or one of its default Accessibility shortcuts.
        case systemKey
        /// The shield ended while recording, for the reason `begin` would give for not holding keys back (`.voiceOver`:
        /// VoiceOver came on; `.unavailable`: the tap was disabled from outside). Keys may now reach other apps first.
        case shieldLost(Mode)
        /// The system switched the tap off for a moment (`tapDisabledByTimeout`) and it is back: modifier changes in
        /// between went past it, so what the recorder holds of the modifiers down may be wrong and it starts over.
        case tapResumed
    }

    /// One `begin`, ended by `end` or by the next `begin`.
    public struct Session: Equatable, Sendable {
        fileprivate let id = UUID()
        public let mode: Mode
    }

    /// The parts that need a trusted process and a live window server. The real tap needs Accessibility, which test
    /// runners do not have, so the session lifecycle (at most one tap, everything restored on end) is verified with a double.
    @MainActor
    struct System {
        var isTrusted: () -> Bool
        var isSecureInputOn: () -> Bool
        var isVoiceOverOn: () -> Bool
        /// Whether SlashVibe is active with its key window on screen: a minimized window or another Space keeps the app
        /// active while no recorder is visible, and keys must then reach whatever the user turns to.
        var isRecorderInFront: () -> Bool
        /// Switches the system shortcuts off while SlashVibe is frontmost; returns the call that switches them back on.
        var suspendSystemShortcuts: () -> () -> Void
        /// Creates and enables the tap that calls `handleTap`; nil when the system refuses it.
        var installTap: @MainActor (KeymapRecordingShield) -> Tap?
    }

    struct Tap {
        let reenable: @MainActor () -> Void
        let remove: @MainActor () -> Void
    }

    private let setDictationKeyPaused: (Bool) -> Void
    private let system: System
    // A recorder can remain open locally after losing interception. Only a live
    // tap owns the corresponding suspension of system shortcuts.
    private var recording: (session: Session, onInput: @MainActor (Input) -> Void)?
    private var interception: (tap: Tap, restore: () -> Void)?

    public convenience init(setDictationKeyPaused: @escaping (Bool) -> Void) {
        self.init(setDictationKeyPaused: setDictationKeyPaused, system: .live)
    }

    init(setDictationKeyPaused: @escaping (Bool) -> Void, system: System) {
        self.setDictationKeyPaused = setDictationKeyPaused
        self.system = system
    }

    /// Starts a session that hands keys to `onInput` until it ends. A session still open is ended first, so there is never
    /// a second tap.
    public func begin(onInput: @escaping @MainActor (Input) -> Void) -> Session {
        if let recording { end(recording.session) }
        // Right Command is SlashVibe's own dictation key; while recording, pressing it records it instead.
        setDictationKeyPaused(true)
        let session = Session(mode: shield())
        recording = (session, onInput)
        return session
    }

    /// Removes the tap, switches system shortcuts back on and resumes the dictation key. Ending a session that already
    /// ended, or that a later `begin` replaced, does nothing: a recorder leaving the screen late cannot end its successor.
    public func end(_ session: Session) {
        guard recording?.session == session else { return }
        recording = nil
        dropShield()
        setDictationKeyPaused(false)
    }

    private func shield() -> Mode {
        if let reason = Mode.restriction(trusted: system.isTrusted(), voiceOver: system.isVoiceOverOn(),
                                         secureInput: system.isSecureInputOn()) { return reason }
        let restore = system.suspendSystemShortcuts()
        guard let tap = system.installTap(self) else {
            restore()
            SlashVibeLog.log("keymap recording tap not created: other apps' shortcuts may take keys first",
                             category: .display, level: .error)
            return .unavailable
        }
        interception = (tap, restore)
        return .shielded
    }

    /// Whether the shortcut is already taken where a posted key event meets it first: a macOS shortcut or another app's
    /// global hotkey. Checked once per new capture; it never blocks saving.
    public func conflict(keyCode: UInt16, modifiers: KeymapStepPerformer.Modifiers) -> KeymapShortcutConflict? {
        KeymapShortcutConflicts.find(keyCode: keyCode, modifiers: modifiers)
    }

    private func dropShield() {
        guard let interception else { return }
        self.interception = nil
        interception.tap.remove()
        interception.restore()
    }

    /// Returns whether the event goes on to the rest of the system.
    func handleTap(type: CGEventType, event: CGEvent) -> Bool {
        guard let interception, let recording else { return true }
        switch Self.verdict(type: type, event: event, recorderInFront: system.isRecorderInFront(),
                            voiceOver: system.isVoiceOverOn()) {
        case .pass(let input):
            if let input { recording.onInput(input) }
            return true
        case .swallow(let input):
            if let input { recording.onInput(input) }
            return false
        case .reenableTap:
            interception.tap.reenable()
            recording.onInput(.tapResumed)
            return true
        case .dropShield(let reason):
            SlashVibeLog.log("keymap recording continues without interception: \(reason)",
                             category: .display, level: reason == .voiceOver ? .info : .warning)
            dropShield()
            recording.onInput(.shieldLost(reason))
            return true
        }
    }

    enum Verdict: Equatable, Sendable {
        /// The event goes on; the input, if any, is recorded as well.
        case pass(Input?)
        /// The event is discarded; the input, if any, is recorded.
        case swallow(Input?)
        case reenableTap
        case dropShield(Mode)
    }

    nonisolated static let escapeKeyCode: UInt16 = 53
    /// `NX_SYSDEFINED`, which `CGEventType` has no case for (IOKit `IOLLEvent.h`).
    nonisolated static let systemDefinedType: UInt32 = 14
    /// `NX_SUBTYPE_POWER_KEY` and `NX_SUBTYPE_AUX_CONTROL_BUTTONS` (IOKit `IOLLEvent.h`); mouse buttons arrive as system-defined events too (subtype 7).
    nonisolated private static let systemKeySubtypes: Set<Int16> = [1, 8]
    /// Key state in bits 8-15 of an aux control button's `data1`: 0x0A down, 0x0B up (IOKit `ev_keymap.h`).
    nonisolated private static let auxKeyDownState = 0x0A

    nonisolated static func verdict(
        type: CGEventType, event: CGEvent, recorderInFront: Bool, voiceOver: Bool = false
    ) -> Verdict {
        // VoiceOver's keys must pass through even if the tap just timed out.
        if voiceOver { return .dropShield(.voiceOver) }
        switch type {
        case .tapDisabledByTimeout: return .reenableTap
        case .tapDisabledByUserInput: return .dropShield(.unavailable)
        default: break
        }
        // SlashVibe's own posted keys, and every key while the recorder is not in front, are none of the recorder's business:
        // the shield never swallows a key bound elsewhere, even if a teardown was missed.
        if isSlashVibePosted(event) { return .pass(nil) }
        guard recorderInFront else { return .pass(nil) }
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = modifiers(event.flags)
        // Left for macOS, which keeps these on in the hot key mode the session pushes. If the user switched one off, the
        // key reaches SlashVibe after this and the recorder's local monitor records it; a repeat must not report it again then.
        if type == .keyDown || type == .keyUp, isAccessibilityShortcut(keyCode: keyCode, modifiers: modifiers) {
            let isPress = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
            return .pass(isPress ? .systemKey : nil)
        }
        switch type {
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return .swallow(nil) }
            if keyCode == escapeKeyCode, modifiers.isEmpty { return .swallow(.cancel) }
            return .swallow(.keyDown(keyCode: keyCode, modifiers: modifiers))
        case .keyUp:
            return .swallow(nil)
        case .flagsChanged:
            // Passed on so AppKit's modifier state stays right.
            return .pass(.modifiersChanged(keyCode: keyCode, modifiers: modifiers, fnDown: event.flags.contains(.maskSecondaryFn)))
        default:
            guard type.rawValue == systemDefinedType else { return .pass(nil) }
            return .pass(isSystemKeyPress(event) ? .systemKey : nil)
        }
    }

    /// Whether SlashVibe posted the event itself (`SyntheticInputMarker`): such keys are never recorded. The recorder's local
    /// monitor asks too, because a marked key the tap lets through comes back to SlashVibe, the frontmost app.
    public nonisolated static func isSlashVibePosted(_ event: NSEvent) -> Bool {
        event.cgEvent.map(isSlashVibePosted) ?? false
    }

    nonisolated private static func isSlashVibePosted(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == SyntheticInputMarker.value
    }

    /// macOS's default Accessibility shortcuts (System Settings, Keyboard Shortcuts, Accessibility): zoom on or off, in,
    /// out and image smoothing; invert colors; contrast up and down; VoiceOver; the Accessibility Shortcuts panel.
    /// The tap runs before the system's shortcut matcher: a key it swallows never reaches the hot key mode's Universal
    /// Access exception.
    /// Shortcuts the user reassigned are not known here and are recorded like any other key.
    nonisolated private static let accessibilityShortcuts: [(keyCode: Int, modifiers: KeymapStepPerformer.Modifiers)] = [
        (kVK_ANSI_8, [.option, .command]), (kVK_ANSI_Equal, [.option, .command]), (kVK_ANSI_Minus, [.option, .command]),
        (kVK_ANSI_Backslash, [.option, .command]), (kVK_ANSI_8, [.control, .option, .command]),
        (kVK_ANSI_Period, [.control, .option, .command]), (kVK_ANSI_Comma, [.control, .option, .command]),
        (kVK_F5, [.command]), (kVK_F5, [.option, .command]),
    ]

    nonisolated private static func isAccessibilityShortcut(keyCode: UInt16, modifiers: KeymapStepPerformer.Modifiers) -> Bool {
        accessibilityShortcuts.contains { Int(keyCode) == $0.keyCode && modifiers == $0.modifiers }
    }

    nonisolated private static func isSystemKeyPress(_ event: CGEvent) -> Bool {
        guard let systemEvent = NSEvent(cgEvent: event), systemKeySubtypes.contains(systemEvent.subtype.rawValue) else {
            return false
        }
        return systemEvent.subtype.rawValue != 8 || (systemEvent.data1 & 0xFF00) >> 8 == auxKeyDownState
    }

    /// The modifiers held in an AppKit event, read the same way as the tap's: `NSEvent.ModifierFlags` carry the
    /// `CGEventFlags` mask bits.
    public nonisolated static func modifiers(_ event: NSEvent) -> KeymapStepPerformer.Modifiers {
        modifiers(CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)))
    }

    nonisolated static func modifiers(_ flags: CGEventFlags) -> KeymapStepPerformer.Modifiers {
        var modifiers: KeymapStepPerformer.Modifiers = []
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        return modifiers
    }
}

extension KeymapRecordingShield.System {
    static let live = KeymapRecordingShield.System(
        isTrusted: { AccessibilityPermissionManager.isTrusted() },
        isSecureInputOn: { IsSecureEventInputEnabled() },
        isVoiceOverOn: { NSWorkspace.shared.isVoiceOverEnabled },
        isRecorderInFront: {
            let app = NSApplication.shared
            guard app.isActive, let window = app.keyWindow else { return false }
            return window.isVisible && !window.isMiniaturized && window.isOnActiveSpace
        },
        suspendSystemShortcuts: {
            // Not thread safe; reverts by itself when SlashVibe deactivates or exits (CarbonEvents.h, "PushSymbolicHotKeyMode").
            // Universal Access shortcuts (zoom, VoiceOver on and off) stay on for the people who depend on them; the tap lets
            // their default keys through (`accessibilityShortcuts`).
            let token = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabledExceptUniversalAccess))
            return { PopSymbolicHotKeyMode(token) }
        },
        installTap: installHIDHeadTap
    )

    /// The tap runs on the main run loop: it exists only while SlashVibe is frontmost with the recorder open, so every key
    /// it delays was bound for SlashVibe's own main thread anyway. A HID head tap runs before every session tap, every
    /// Carbon hotkey and the system shortcut matcher, and may discard events (`CGEvent.h`, "CGEventTapCreate").
    private static func installHIDHeadTap(_ shield: KeymapRecordingShield) -> KeymapRecordingShield.Tap? {
        let types = [CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.flagsChanged.rawValue,
                     KeymapRecordingShield.systemDefinedType]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1)) }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: shieldTapCallback,
                                           userInfo: Unmanaged.passUnretained(shield).toOpaque()) else {
            return nil
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return KeymapRecordingShield.Tap(
            reenable: { CGEvent.tapEnable(tap: port, enable: true) },
            remove: {
                CGEvent.tapEnable(tap: port, enable: false)
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                CFMachPortInvalidate(port)
            }
        )
    }
}

/// Runs on the main thread: the tap's run loop source is on the main run loop, so the event and the shield never leave it.
private let shieldTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    nonisolated(unsafe) let mainThreadEvent = event
    nonisolated(unsafe) let shieldPointer = userInfo
    let passes = MainActor.assumeIsolated {
        Unmanaged<KeymapRecordingShield>.fromOpaque(shieldPointer).takeUnretainedValue()
            .handleTap(type: type, event: mainThreadEvent)
    }
    return passes ? Unmanaged.passUnretained(event) : nil
}
