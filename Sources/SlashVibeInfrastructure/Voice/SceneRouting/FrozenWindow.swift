import AppKit
import CoreGraphics
import Foundation

/// The target window frozen at key-down (the product of exact binding).
/// `windowID` is the window server's immutable identifier, from the same source as `SCWindow.windowID` —
/// visual capture uses it to locate the unique SCWindow and captures only that one window.
public struct FrozenWindow: Sendable, Equatable {
    public let windowID: CGWindowID
    /// AX window frame (global screen coordinates, points).
    public let frame: CGRect
    public let owningPID: pid_t
    public let title: String?
    /// The time point of freezing (anchor capture).
    public let frozenAt: Date

    public init(windowID: CGWindowID, frame: CGRect, owningPID: pid_t, title: String?, frozenAt: Date) {
        self.windowID = windowID
        self.frame = frame
        self.owningPID = owningPID
        self.title = title
        self.frozenAt = frozenAt
    }
}

/// Only matching windows of the original process are eligible. OCR can use a center hit
/// to disambiguate them, but it can never add a candidate after key-down.
struct FocusedWindowBinder: Sendable {
    /// Frame alignment tolerance (points): rounding differences between the AX and CG sides.
    private static let frameTolerance: CGFloat = 2

    private let candidates: [FrozenWindow]

    /// Capture the candidate set once. A later hit can only disambiguate these original windows.
    init?(windowElement: AXUIElement, processIdentifier: pid_t) {
        let frozenAt = Date()
        guard let frame = Self.axFrame(of: windowElement), !frame.isEmpty else { return nil }
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        self.init(frame: frame, processIdentifier: processIdentifier, frozenAt: frozenAt,
                  windows: infos.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? Int32) == processIdentifier,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return (id, rect, info[kCGWindowName as String] as? String)
        })
    }

    init?(frame: CGRect, processIdentifier: pid_t, frozenAt: Date,
          windows: [(id: CGWindowID, bounds: CGRect, title: String?)]) {
        candidates = windows.compactMap { window in
            guard window.id != 0, Self.framesMatch(window.bounds, frame) else { return nil }
            return FrozenWindow(windowID: window.id, frame: frame, owningPID: processIdentifier,
                                title: window.title, frozenAt: frozenAt)
        }
        guard !candidates.isEmpty else { return nil }
    }

    func bind(hitTest: @Sendable (CGPoint) async -> Int = { point in
        await MainActor.run { NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) }
    }) async -> FrozenWindow? {
        guard !Task.isCancelled, let first = candidates.first else { return nil }
        if candidates.count == 1 { return first }
        // AX uses the top left of the primary display. AppKit uses the bottom left.
        let point = CGPoint(x: first.frame.midX, y: CGDisplayBounds(CGMainDisplayID()).maxY - first.frame.midY)
        let number = await hitTest(point)
        guard !Task.isCancelled, let id = CGWindowID(exactly: number) else { return nil }
        return candidates.first { $0.windowID == id }
    }

    static func matches(_ frozen: FrozenWindow, window: AXUIElement) -> Bool {
        guard AXUIElementSetMessagingTimeout(window, 0.1) == .success,
              let frame = axFrame(of: window) else { return false }
        return framesMatch(frozen.frame, frame)
    }

    static func framesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= frameTolerance
            && abs(lhs.origin.y - rhs.origin.y) <= frameTolerance
            && abs(lhs.width - rhs.width) <= frameTolerance
            && abs(lhs.height - rhs.height) <= frameTolerance
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID() else { return nil }
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }
}
