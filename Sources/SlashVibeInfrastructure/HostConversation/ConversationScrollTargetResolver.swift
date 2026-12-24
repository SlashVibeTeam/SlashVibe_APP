import AppKit
import Foundation
import SlashVibeDeviceProtocols

/// The main actor holds geometry and opaque identities. Only the shared resolver sends
/// AX messages through these handles, including observer registration.
struct ConversationScrollTarget: @unchecked Sendable {
    let pid: pid_t
    let window: AXUIElement
    var windowFrame: CGRect
    let relativePoint: CGPoint
    var context: AXUIElement? = nil

    var point: CGPoint {
        CGPoint(x: windowFrame.minX + relativePoint.x, y: windowFrame.minY + relativePoint.y)
    }

    @MainActor
    static func foregroundPID(bundleID: String) throws -> pid_t {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == bundleID else {
            throw HostConversationScrollError.targetUnavailable
        }
        return app.processIdentifier
    }

    @MainActor
    static func send(pixels: Int, at point: CGPoint) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: Int32(clamping: -pixels), wheel2: 0, wheel3: 0) else {
            throw HostConversationScrollError.eventCreationFailed
        }
        event.location = point
        event.flags = []
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.post(tap: .cgSessionEventTap)
    }
}

actor ConversationScrollTargetResolver {
    static let shared = ConversationScrollTargetResolver()

    private init() {}

    func resolveClaude(pid: pid_t, guiSessionID: String) throws -> ConversationScrollTarget {
        try Task.checkCancellation()
        return try ClaudeConversationScrollTargetResolver().resolve(pid: pid, guiSessionID: guiSessionID)
    }

    func isCurrent(_ target: ConversationScrollTarget, guiSessionID: String) -> Bool {
        !Task.isCancelled && ClaudeConversationScrollTargetResolver().isCurrent(target, guiSessionID: guiSessionID)
    }

    func focusedFrame(_ target: ConversationScrollTarget) -> CGRect? {
        guard !Task.isCancelled, AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(target.pid)
        guard let window = element(app, kAXFocusedWindowAttribute), CFEqual(window, target.window) else { return nil }
        return Self.frame(window)
    }

    func resolve(pid: pid_t) throws -> ConversationScrollTarget {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw ProbeError.unavailable("Accessibility permission is missing") }
        let app = AXUIElementCreateApplication(pid)
        guard let window = element(app, kAXFocusedWindowAttribute), let windowFrame = Self.frame(window) else {
            throw ProbeError.unavailable("Codex did not expose a focused window")
        }
        // Search only the visible lower part of this window. Never use the
        // pointer or the most recently active task as a substitute for a composer.
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        let lowerHalf = CGRect(x: windowFrame.minX, y: windowFrame.midY, width: windowFrame.width, height: windowFrame.height / 2)
        var stack = [window]
        var visited: [AXUIElement] = []
        var composers: [CGRect] = []
        while let node = stack.popLast() {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, visited.count < 1200 else {
                throw ProbeError.unavailable("Automatic calibration search limit reached; no scroll sent")
            }
            if visited.contains(where: { CFEqual($0, node) }) { continue }
            visited.append(node)
            if (Self.attribute(node, "AXHidden") as? Bool) == true { continue }
            let bounds = Self.frame(node)
            if let bounds, !bounds.isEmpty, !bounds.intersects(lowerHalf) { continue }
            if (Self.attribute(node, kAXRoleAttribute) as? String) == kAXTextAreaRole,
               let bounds {
                var settable = DarwinBoolean(false)
                if AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable) == .success,
                   settable.boolValue {
                    composers.append(bounds)
                }
            }
            if let children = Self.attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                stack.append(contentsOf: children)
            }
        }
        guard let point = ConversationScrollCalibration.point(window: windowFrame, composers: composers) else {
            throw ProbeError.unavailable("Could not identify exactly one visible conversation composer; no scroll sent")
        }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit else {
            throw ProbeError.unavailable("Inferred conversation point is not accessible")
        }
        var current: AXUIElement? = hit
        var area: AXUIElement?
        var belongsToWindow = false
        for _ in 0..<64 {
            try Task.checkCancellation()
            guard let node = current else { break }
            let role = Self.attribute(node, kAXRoleAttribute) as? String ?? "unknown"
            guard role != kAXTextAreaRole, role != kAXTextFieldRole else {
                throw ProbeError.unavailable("Inferred point overlaps an input field; no scroll sent")
            }
            if area == nil, role == kAXScrollAreaRole { area = node }
            if CFEqual(node, window) { belongsToWindow = true; break }
            current = element(node, kAXParentAttribute)
        }
        guard belongsToWindow, area != nil else {
            throw ProbeError.unavailable("Inferred point is not inside this window's accessible scroll area")
        }
        return ConversationScrollTarget(pid: pid, window: window, windowFrame: windowFrame,
            relativePoint: CGPoint(x: point.x - windowFrame.minX, y: point.y - windowFrame.minY))
    }

    nonisolated private static func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(node, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = Self.attribute(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    nonisolated static func frame(_ node: AXUIElement) -> CGRect? {
        guard let p = Self.attribute(node, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = Self.attribute(node, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }


    enum ProbeError: LocalizedError {
        case unavailable(String)
        var errorDescription: String? { if case .unavailable(let reason) = self { reason } else { nil } }
    }
}

/// Conservative prototype policy: ambiguous panes are rejected, not ranked.
enum ConversationScrollCalibration {
    static func composerFrame(window: CGRect, composers: [CGRect]) -> CGRect? {
        guard window.width >= 320, window.height >= 300 else { return nil }
        let candidates = composers.filter {
            !$0.isEmpty && window.contains($0)
                && $0.width >= max(180, window.width * 0.25)
                && $0.height >= 18 && $0.height <= window.height * 0.45
                && $0.minY >= window.minY + window.height * 0.55
        }
        guard candidates.count == 1, let composer = candidates.first else { return nil }
        return composer
    }

    static func point(window: CGRect, composers: [CGRect]) -> CGPoint? {
        guard let composer = composerFrame(window: window, composers: composers) else { return nil }
        let top = window.minY + 80
        let bottom = composer.minY - 80
        guard bottom - top >= 80 else { return nil }
        return CGPoint(x: composer.midX, y: (top + bottom) / 2)
    }
}
