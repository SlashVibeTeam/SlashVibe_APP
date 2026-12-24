import AppKit
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

@MainActor
public final class CodexConversationScrollAdapter: HostConversationScrollPort {
    private var target: ConversationScrollTarget?
    private var anchor: JumpAnchor?
    private var delivering = false
    private var observation: (any ConversationScrollWindowSubscription)?
    private var observationID: UUID?
    private var revision: UInt64 = 0
    private var geometryRevision: UInt64 = 0
    private var resized = false
    private let foregroundPID: () throws -> pid_t
    private let resolveTarget: @Sendable (pid_t) async throws -> ConversationScrollTarget
    private let observeWindow: @MainActor (ConversationScrollTarget, @escaping @MainActor (ConversationScrollWindowChange) -> Void) async throws -> any ConversationScrollWindowSubscription
    private let focusedFrame: @Sendable (ConversationScrollTarget) async -> CGRect?
    private let isForeground: @MainActor (pid_t) -> Bool
    private let sendPixels: @MainActor (Int, CGPoint) throws -> Void
    private let isTrusted: @Sendable () -> Bool

    public convenience init() {
        self.init(
            foregroundPID: { try ConversationScrollTarget.foregroundPID(bundleID: "com.openai.codex") },
            resolveTarget: { try await ConversationScrollTargetResolver.shared.resolve(pid: $0) },
            observeWindow: { try await ConversationScrollWindowObserver(target: $0, onChange: $1) },
            focusedFrame: { await ConversationScrollTargetResolver.shared.focusedFrame($0) },
            isForeground: { NSWorkspace.shared.frontmostApplication?.processIdentifier == $0 },
            sendPixels: ConversationScrollTarget.send,
            isTrusted: { AXIsProcessTrusted() }
        )
    }

    init(foregroundPID: @escaping () throws -> pid_t,
         resolveTarget: @escaping @Sendable (pid_t) async throws -> ConversationScrollTarget,
         observeWindow: @escaping @MainActor (ConversationScrollTarget, @escaping @MainActor (ConversationScrollWindowChange) -> Void) async throws -> any ConversationScrollWindowSubscription,
         focusedFrame: @escaping @Sendable (ConversationScrollTarget) async -> CGRect?,
         isForeground: @escaping @MainActor (pid_t) -> Bool,
         sendPixels: @escaping @MainActor (Int, CGPoint) throws -> Void,
         isTrusted: @escaping @Sendable () -> Bool) {
        self.foregroundPID = foregroundPID
        self.resolveTarget = resolveTarget
        self.observeWindow = observeWindow
        self.focusedFrame = focusedFrame
        self.isForeground = isForeground
        self.sendPixels = sendPixels
        self.isTrusted = isTrusted
    }

    public func prepare(for anchor: JumpAnchor) async throws(HostConversationScrollError) {
        guard case .application(.codexThread) = anchor else { resetTarget(); throw .unsupportedHost }
        if self.anchor == anchor { clearTarget() } else { resetTarget() }
        let request = revision
        do {
            try validate(request)
            if target == nil { try await locate(for: anchor, request: request) }
            _ = try await currentTarget(request)
            delivering = true
        } catch {
            if request == revision { resetTarget() }
            throw error
        }
    }

    public func scroll(pixels: Int, stillCurrent: @MainActor () -> Bool = { true }) async throws(HostConversationScrollError) {
        guard pixels != 0 else { return }
        guard delivering else { throw .targetChanged }
        let request = revision
        let current: ConversationScrollTarget
        do { current = try await currentTarget(request) }
        catch {
            if request == revision { resetTarget() }
            throw error
        }
        guard stillCurrent() else { throw .targetChanged }
        do { try sendPixels(pixels, current.point) }
        catch { throw .eventCreationFailed }
    }

    /// Ending a gesture retains calibration and its window observation.
    public func clearTarget() {
        revision &+= 1
        delivering = false
    }

    /// A return, new handoff or transport session drops calibration entirely.
    public func resetTarget() {
        clearTarget()
        target = nil
        anchor = nil
        observationID = nil
        observation?.cancel()
        observation = nil
    }

    private func validate(_ request: UInt64, pid: pid_t? = nil) throws(HostConversationScrollError) {
        guard request == revision, !Task.isCancelled else { throw .targetChanged }
        guard isTrusted() else { throw .permissionMissing }
        if let pid, !isForeground(pid) { throw .targetChanged }
    }

    private func currentTarget(_ request: UInt64) async throws(HostConversationScrollError) -> ConversationScrollTarget {
        while var current = target, let anchor {
            try validate(request, pid: current.pid)
            let geometry = geometryRevision
            let frame = await focusedFrame(current)
            try validate(request, pid: current.pid)
            guard let frame else { throw .targetChanged }
            // A notification during the AX query invalidates its sample. Do not post at an old point.
            guard geometry == geometryRevision else { continue }
            if resized || frame.size != current.windowFrame.size {
                try await locate(for: anchor, request: request)
                continue
            }
            current.windowFrame = frame
            target = current
            return current
        }
        throw .targetChanged
    }

    private func locate(for anchor: JumpAnchor, request: UInt64) async throws(HostConversationScrollError) {
        let previous = target
        let unavailable: HostConversationScrollError = previous == nil ? .targetUnavailable : .targetChanged
        let pid: pid_t
        do { pid = try foregroundPID() }
        catch { throw unavailable }
        let resolved: ConversationScrollTarget
        do { resolved = try await resolveTarget(pid) }
        catch { throw unavailable }
        guard resolved.pid == pid else { throw .targetChanged }
        try validate(request, pid: resolved.pid)
        if let previous, !CFEqual(previous.window, resolved.window) { throw .targetChanged }
        let id = UUID()
        let next: any ConversationScrollWindowSubscription
        do {
            next = try await observeWindow(resolved) { [weak self] change in
                guard let self, self.observationID == id else { return }
                switch change {
                case .moved: self.geometryRevision &+= 1
                case .resized: self.resized = true; self.geometryRevision &+= 1
                case .focusChanged, .destroyed: self.resetTarget()
                }
            }
        } catch { throw unavailable }
        do { try validate(request, pid: resolved.pid) }
        catch { next.cancel(); throw error }
        observation?.cancel()
        observation = next
        observationID = id
        resized = false
        target = resolved
        self.anchor = anchor
    }
}
