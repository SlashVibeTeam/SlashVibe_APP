import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import SlashVibeDomain

/// Key-down classification finishes before the publisher shares the anchor.
/// After publication only AXCaptureActor reads this field's attributes.
/// Paste compares its identity and uses a fresh field reference for value reads.
public struct CapturedFocusedElement: @unchecked Sendable {
    let element: AXUIElement

    public init(element: AXUIElement) {
        self.element = element
    }
}

/// Read the entire key-down destination in one operation. Waiting for AppKit
/// here would hold up recognition even when no screen context was requested.
public protocol CapturedFocusedElementSource: Sendable {
    func capturedSourceApplication() -> CapturedSourceApplication?
}

extension CapturedFocusedElementSource {
    func isCurrent(_ source: CapturedSourceApplication) -> Bool {
        capturedSourceApplication() === source && !Task.isCancelled
    }

    /// A foreground change can veto a cloud read, never choose its destination.
    func canReadCloudText(_ source: CapturedSourceApplication) -> Bool {
        isCurrent(source) && source.window != nil && source.focus != nil
            && AccessibilityPermissionManager.isTrusted() && !IsSecureEventInputEnabled()
            && source.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
}

/// Each recording publishes a new immutable reference, even if the user
/// dictates into the same field twice. AX and OCR share the paste destination.
public final class CapturedSourceApplication: Sendable {
    let processIdentifier: pid_t
    let identity: AppIdentity
    let target: CapturedFocusTarget?
    var window: AXUIElement? { target?.windowElement }
    var windowBinding: FocusedWindowBinder? { target?.windowBinding }
    var focus: CapturedFocusedElement? {
        target?.rawFocusedElement.map { CapturedFocusedElement(element: $0) }
    }
    /// Re-read only to veto a stale hit. Neither the input nor its window can be replaced.
    func stillMatches(_ frozen: FrozenWindow, checkField: Bool) -> Bool {
        guard !Task.isCancelled, let window, frozen.owningPID == processIdentifier,
              let current = FocusIdentity.read(processIdentifier: processIdentifier, needsField: checkField),
              CFEqual(current.window, window),
              FocusedWindowBinder.matches(frozen, window: current.window) else { return false }
        if !checkField { return true }
        guard let field = current.field, let original = focus?.element else { return false }
        return CFEqual(field, original)
    }

    init(processIdentifier: pid_t, identity: AppIdentity, target: CapturedFocusTarget?) {
        precondition(target == nil || target?.processIdentifier == processIdentifier)
        self.processIdentifier = processIdentifier
        self.identity = identity
        self.target = target
    }
}
