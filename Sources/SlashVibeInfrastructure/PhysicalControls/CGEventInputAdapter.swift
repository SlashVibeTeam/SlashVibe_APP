import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Default Return / Undo CGEvent handlers and the Agent stop-shortcut adapter.
/// Injected into Application by `SpeechComposition` / `AgentComposition`;
/// the Application layer itself does not depend on CoreGraphics — OS adapter behavior lives in this layer.
public enum CGEventInputAdapter {
    /// Both events must carry the marker so neither edge is fed back into recording.
    static func shortcutEvents(keyCode: CGKeyCode, flags: CGEventFlags, source: CGEventSource?) -> [CGEvent]? {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return nil
        }
        for event in [down, up] {
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value)
        }
        return [down, up]
    }

    @concurrent
    public static func stopFocusedAgentTask() async {
        guard !Task.isCancelled, let app = NSWorkspace.shared.frontmostApplication,
              let bundleIdentifier = app.bundleIdentifier,
              let policy = FocusedAgentTaskStopPolicy(rawValue: bundleIdentifier) else { return }
        let pid = app.processIdentifier
        guard let presses = focusedStopPressCount(pid: pid, policy: policy) else {
            SlashVibeLog.log("Agent stop skipped: focus a supported Code conversation input", category: .display, level: .warning)
            return
        }
        for index in 0..<presses {
            if index > 0 {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
            guard await postEscape(to: pid) else { return }
        }
        SlashVibeLog.log("Agent stop shortcut dispatched to \(bundleIdentifier)", category: .display, level: .info)
    }

    /// Keep the last focus check and both key edges together with the app's other keyboard actions.
    @MainActor
    private static func postEscape(to pid: pid_t) -> Bool {
        guard !Task.isCancelled else { return false }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            SlashVibeLog.log("Agent stop skipped: foreground application changed", category: .display, level: .warning)
            return false
        }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let events = shortcutEvents(keyCode: 53, flags: [], source: source) else {
            SlashVibeLog.log("Agent stop failed: cannot create Escape events", category: .display, level: .error)
            return false
        }
        events.forEach { $0.postToPid(pid) }
        return true
    }

    private static func focusedStopPressCount(pid: pid_t, policy: FocusedAgentTaskStopPolicy) -> Int? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            AXUIElementSetMessagingTimeout(element, 0.1)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        guard let focused = attribute(application, kAXFocusedUIElementAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        var element = focused as! AXUIElement
        let role = attribute(element, kAXRoleAttribute) as? String
        let isTextInput = role == kAXTextAreaRole || role == kAXTextFieldRole
        guard isTextInput else { return nil }
        if let count = policy.escapePressCount(isTextInput: isTextInput) { return count }
        for _ in 0..<24 {
            guard !Task.isCancelled else { return nil }
            if attribute(element, kAXRoleAttribute) as? String == "AXWebArea" {
                let urlValue = attribute(element, kAXURLAttribute)
                let url = (urlValue as? URL)?.absoluteString ?? (urlValue as? String)
                let title = attribute(element, kAXTitleAttribute) as? String
                if let count = policy.escapePressCount(
                    isTextInput: isTextInput,
                    contextURL: url, contextTitle: title
                ) { return count }
            }
            guard let parent = attribute(element, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = parent as! AXUIElement
        }
        return nil
    }

    public static let returnKey: @Sendable () -> Void = {
        guard let source = CGEventSource(stateID: .combinedSessionState)
            ?? CGEventSource(stateID: .hidSystemState)
        else {
            return
        }
        let returnKeyCode: CGKeyCode = 36
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: returnKeyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: returnKeyCode, keyDown: false)
        for event in [keyDown, keyUp] {
            event?.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value)
            event?.post(tap: .cghidEventTap)
        }
    }

    public static let undoTextInput: @Sendable () -> Void = {
        guard let source = CGEventSource(stateID: .combinedSessionState)
            ?? CGEventSource(stateID: .hidSystemState)
        else {
            return
        }
        let zKeyCode: CGKeyCode = 6
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: zKeyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: zKeyCode, keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        for event in [keyDown, keyUp] {
            event?.setIntegerValueField(.eventSourceUserData, value: SyntheticInputMarker.value)
            event?.post(tap: .cghidEventTap)
        }
    }
}
