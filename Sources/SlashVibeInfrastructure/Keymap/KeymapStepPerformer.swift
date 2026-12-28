import AppKit
import CoreGraphics
import Foundation
import SlashVibeDomain

/// The execution side of "step strings" in the mapping file: simulate shortcuts, type text, open apps or URLs.
/// Simulating keys needs Accessibility permission; the caller checks it before the step by `KeymapStep.needsAccessibility`
/// (Application `KeymapStepRunner`). Text also rechecks after preparation because the system silently drops events without permission.
public enum KeymapStepPerformer {
    public enum Outcome: Equatable, Sendable {
        case done
        case failed(String)
    }

    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1 << 0)
        public static let shift = Modifiers(rawValue: 1 << 1)
        public static let option = Modifiers(rawValue: 1 << 2)
        public static let control = Modifiers(rawValue: 1 << 3)
    }

    /// Owns synchronous application-directory scans so they do not block the main actor.
    private static let applicationLookupQueue = DispatchQueue(label: "com.slashvibe.keymap.application-lookup", qos: .utility)

    /// Posted at the HID tap like the keyboard's own keys, so a macOS shortcut or another app's global hotkey takes them first
    /// (the recorder warns about both: `KeymapShortcutConflicts`).
    @MainActor
    public static func pressShortcut(keyCode: UInt16, modifiers: Modifiers) -> Outcome {
        let source = CGEventSource(stateID: .combinedSessionState) ?? CGEventSource(stateID: .hidSystemState)
        guard source != nil, let events = shortcutEvents(keyCode: keyCode, modifiers: modifiers, source: source) else {
            return .failed("cannot create key events")
        }
        events.forEach { $0.post(tap: .cghidEventTap) }
        return .done
    }

    /// The key down and key up of a shortcut, flags only (no separate modifier key events), carrying `SyntheticInputMarker`.
    static func shortcutEvents(keyCode: UInt16, modifiers: Modifiers, source: CGEventSource?) -> [CGEvent]? {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        return CGEventInputAdapter.shortcutEvents(keyCode: keyCode, flags: flags, source: source)
    }

    /// A synthetic keyboard event as it will be posted.
    public struct KeyEvent: Equatable {
        public let type: CGEventType
        public let keyCode: UInt16
        public let flags: CGEventFlags
    }

    /// A lone modifier key (left Command, right Option ...) is not a key down with flags: apps see it as two flags changes,
    /// the press carrying the modifier and its device side bit, the release carrying none, as the hardware sends them.
    /// Returns nil for a key code that is not one of the eight side-specific modifier keys.
    public static func modifierKeyEvents(keyCode: UInt16) -> [KeyEvent]? {
        guard let down = modifierKeyFlags[keyCode] else { return nil }
        return [
            KeyEvent(type: .flagsChanged, keyCode: keyCode, flags: down.union(.maskNonCoalesced)),
            KeyEvent(type: .flagsChanged, keyCode: keyCode, flags: .maskNonCoalesced),
        ]
    }

    /// Device-dependent side bits from IOKit `NX_DEVICE*KEYMASK`.
    private static let modifierKeyFlags: [UInt16: CGEventFlags] = [
        55: [.maskCommand, CGEventFlags(rawValue: 0x08)], 54: [.maskCommand, CGEventFlags(rawValue: 0x10)],
        56: [.maskShift, CGEventFlags(rawValue: 0x02)], 60: [.maskShift, CGEventFlags(rawValue: 0x04)],
        58: [.maskAlternate, CGEventFlags(rawValue: 0x20)], 61: [.maskAlternate, CGEventFlags(rawValue: 0x40)],
        59: [.maskControl, CGEventFlags(rawValue: 0x01)], 62: [.maskControl, CGEventFlags(rawValue: 0x2000)],
    ]

    /// Press and release one modifier key. Both events are posted in this call, so the key is never left down.
    /// They carry `SyntheticInputMarker`, so a mapped right Command does not toggle SlashVibe's own dictation.
    @MainActor
    public static func pressModifierKey(keyCode: UInt16) -> Outcome {
        guard let specs = modifierKeyEvents(keyCode: keyCode) else { return .failed("not a modifier key: \(keyCode)") }
        guard let source = CGEventSource(stateID: .combinedSessionState) ?? CGEventSource(stateID: .hidSystemState) else {
            return .failed("cannot create event source")
        }
        var events: [CGEvent] = []
        for spec in specs {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: spec.keyCode, keyDown: true) else {
                return .failed("cannot create key events")
            }
            event.type = spec.type
            event.flags = spec.flags
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value)
            events.append(event)
        }
        events.forEach { $0.post(tap: .cghidEventTap) }
        return .done
    }

    /// Each keyboard event carries at most 20 UTF-16 units. Prepare the chunks before entering
    /// the host action so the permission and cancellation checks apply to the whole sequence.
    struct PreparedText: Sendable {
        let chunks: [[UInt16]]

        init(_ text: String) {
            let units = Array(text.utf16)
            var chunks: [[UInt16]] = []
            var index = 0
            while index < units.count {
                var end = min(index + 20, units.count)
                if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
                chunks.append(Array(units[index..<end]))
                index = end
            }
            self.chunks = chunks
        }

        // Revocation applies between pairs, never between a down and its up.
        func send(to pid: pid_t, foreground: () -> pid_t?, pair: ([UInt16]) -> Bool) -> Outcome {
            for chunk in chunks {
                guard !Task.isCancelled else { return .failed("cancelled") }
                guard foreground() == pid else { return .failed("text target changed") }
                guard pair(chunk) else { return .failed("cannot create key events") }
            }
            return .done
        }
    }

    @concurrent
    public static func typeText(_ text: String) async -> Outcome {
        guard !Task.isCancelled else { return .failed("cancelled") }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return .failed("no foreground application")
        }
        return await postText(PreparedText(text), to: pid)
    }

    // Keep this synchronous with other shortcuts and paste. A queued text
    // step may lose its target while the host is processing a window change.
    @MainActor
    private static func postText(_ text: PreparedText, to pid: pid_t) -> Outcome {
        guard !Task.isCancelled else { return .failed("cancelled") }
        guard AccessibilityPermissionManager.isTrusted() else { return .failed("needs accessibility") }
        guard let source = CGEventSource(stateID: .combinedSessionState) ?? CGEventSource(stateID: .hidSystemState) else {
            return .failed("cannot create event source")
        }
        return text.send(to: pid, foreground: { NSWorkspace.shared.frontmostApplication?.processIdentifier }) { chunk in
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                return false
            }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            down.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value)
            up.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return true
        }
    }

    /// Launch Services looks up a bundle ID before trying an application name.
    public static func openApp(_ app: String) async -> Outcome {
        guard !Task.isCancelled else { return .failed("cancelled") }
        let url: URL? = await withCheckedContinuation { continuation in
            applicationLookupQueue.async {
                let match = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) ?? applicationNamed(app)
                continuation.resume(returning: match)
            }
        }
        guard !Task.isCancelled else { return .failed("cancelled") }
        // The reason goes to the log, and the app name is the user's own text.
        guard let url else { return .failed("app not found") }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return .done
        } catch {
            return .failed("cannot open app: \(LogErrorLabel.describe(error))")
        }
    }

    private static func applicationNamed(_ name: String) -> URL? {
        let fileManager = FileManager.default
        let folders = [FileManager.SearchPathDomainMask.localDomainMask, .userDomainMask, .systemDomainMask]
            .flatMap { fileManager.urls(for: .applicationDirectory, in: $0) }
        return firstApplicationURL(name: name, folders: folders) { fileManager.fileExists(atPath: $0) }
    }

    static func firstApplicationURL(name: String, folders: [URL], fileExists: (String) -> Bool) -> URL? {
        let bundleName = name.hasSuffix(".app") ? name : name + ".app"
        return folders.map { $0.appendingPathComponent(bundleName) }.first { fileExists($0.path) }
    }

    public static func openURL(_ url: URL) -> Outcome {
        NSWorkspace.shared.open(url) ? .done : .failed(cannotOpenReason(url))
    }

    /// The reason goes to the log, so it names the URL by scheme and host: the path and query are user content.
    static func cannotOpenReason(_ url: URL) -> String {
        "cannot open URL scheme=\(url.scheme ?? "-") host=\(url.host ?? "-")"
    }

    public static func frontmostBundleIdentifier() -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }
}
