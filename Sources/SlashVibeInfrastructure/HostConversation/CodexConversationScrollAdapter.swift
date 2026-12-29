import AppKit
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

@HostConversationActor
public final class CodexConversationScrollAdapter: HostConversationScrollPort {
    private var target: ConversationScrollTarget?
    private var anchor: JumpAnchor?
    private var delivering = false
    private var observation: (any ConversationScrollWindowSubscription)?
    private var observationID: UUID?
    private var revision: UInt64 = 0
    private var geometryRevision: UInt64 = 0
    private var resized = false
    private let window: ConversationScrollWindow
    private let resolveTarget: @Sendable (pid_t) async throws -> ConversationScrollTarget
    private let focusedFrame: @Sendable (ConversationScrollTarget) async -> CGRect?
    private let isTrusted: @Sendable () -> Bool

    public nonisolated convenience init() {
        self.init(
            window: .live(bundleID: "com.openai.codex"),
            resolveTarget: { try await ConversationScrollTargetResolver.shared.resolve(pid: $0) },
            focusedFrame: { await ConversationScrollTargetResolver.shared.focusedFrame($0) },
            isTrusted: { AXIsProcessTrusted() }
        )
    }

    nonisolated init(
        window: ConversationScrollWindow,
        resolveTarget: @escaping @Sendable (pid_t) async throws -> ConversationScrollTarget,
        focusedFrame: @escaping @Sendable (ConversationScrollTarget) async -> CGRect?,
        isTrusted: @escaping @Sendable () -> Bool
    ) {
        self.window = window
        self.resolveTarget = resolveTarget
        self.focusedFrame = focusedFrame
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

    public func scroll(pixels: Int, stillCurrent: () -> Bool = { true }) async throws(HostConversationScrollError) {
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
        do { try window.send(pixels, current.point) }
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
        if let pid, !window.isForeground(pid) { throw .targetChanged }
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
        do { pid = try window.foregroundPID() }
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
            next = try await window.observe(resolved) { [weak self] change in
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
