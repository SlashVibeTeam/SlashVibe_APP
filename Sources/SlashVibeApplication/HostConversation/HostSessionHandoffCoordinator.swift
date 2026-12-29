import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The operation number matches a device return. The local ID also distinguishes
/// overlapping simulated jumps, which do not carry an operation number.
struct HostSessionHandoffCoordinator: Sendable {
    enum Outcome: Equatable {
        case opened, failed, stale(opened: Bool)
    }

    enum Effect: Equatable {
        case idle, restore(pid_t?), calibrate(JumpAnchor)
    }

    private struct PendingReturn: Sendable {
        let id: UUID
        let action: ScreenSemanticInteractionAction
        let anchor: JumpAnchor
        let processIdentifier: pid_t?
        let openedFromWaiting: Bool
        var taskID: UInt64 { action.taskID }
        enum Phase: Sendable { case opening, taken, returning, failed }
        var phase = Phase.opening
        var navigationCurrent = true

        func scrollAnchor(taskID: UInt64, requireCompleted: Bool) -> JumpAnchor? {
            guard navigationCurrent, self.taskID == taskID,
                  phase == .taken || (!requireCompleted && phase == .opening) else { return nil }
            return anchor
        }

        var voiceTarget: VoiceTarget? {
            guard navigationCurrent else { return nil }
            return phase == .taken ? .focusedInput : .unresolvedDetail
        }
    }

    private var pendingReturn: PendingReturn?

    var blockedTask: UInt64? {
        pendingReturn?.voiceTarget == .unresolvedDetail ? pendingReturn?.taskID : nil
    }

    func owns(_ id: UUID) -> Bool { pendingReturn?.id == id }

    mutating func begin(
        id: UUID, action: ScreenSemanticInteractionAction, anchor: JumpAnchor,
        openedFromWaiting: Bool, captureOrigin: () -> pid_t?
    ) {
        // Consecutive jumps return to the first app, even when that app was unknown.
        let origin: pid_t?
        if let pendingReturn, pendingReturn.phase != .failed {
            origin = pendingReturn.processIdentifier
        } else {
            origin = captureOrigin()
        }
        pendingReturn = PendingReturn(id: id, action: action, anchor: anchor,
                                      processIdentifier: origin, openedFromWaiting: openedFromWaiting)
    }

    mutating func finish(_ id: UUID, outcome: Outcome) -> Effect? {
        guard var pending = pendingReturn, pending.id == id else { return nil }
        switch outcome {
        case .failed:
            if pending.phase == .returning {
                pendingReturn = nil
            } else {
                pending.phase = .failed
                pendingReturn = pending
            }
            return .idle
        case .stale(let opened):
            pendingReturn = nil
            return opened ? .restore(pending.processIdentifier) : .idle
        case .opened:
            if pending.phase == .returning {
                pendingReturn = nil
                return .restore(pending.processIdentifier)
            }
            pending.phase = .taken
            pendingReturn = pending
            return pending.navigationCurrent ? .calibrate(pending.anchor) : .idle
        }
    }

    func scrollAnchor(taskID: UInt64, requireCompleted: Bool) -> JumpAnchor? {
        pendingReturn?.scrollAnchor(taskID: taskID, requireCompleted: requireCompleted)
    }

    func controlsWaitingScroll(taskID: UInt64) -> Bool {
        pendingReturn?.openedFromWaiting == true && scrollAnchor(taskID: taskID, requireCompleted: true) != nil
    }

    /// A new question ends the previous handoff permanently, even if the
    /// original detail later comes back. Return still names the original open.
    mutating func observeBoard(_ bindings: PublishedInteractionBindings) -> Bool {
        // LIST revokes input before Return arrives. An unfinished jump still
        // needs cancellation when the question it was opening is superseded.
        guard let pending = pendingReturn,
              pending.navigationCurrent || pending.phase == .opening || pending.phase == .returning else { return false }
        let superseded = pending.openedFromWaiting
            ? bindings.binding(forTaskID: pending.taskID)?.waitingID != pending.action.waitingID
            : bindings.hasSelectableWaitingOptions(forTaskID: pending.taskID)
        guard superseded else { return false }
        pendingReturn?.navigationCurrent = false
        return true
    }

    /// Screen keeps the detail card visible after opening its host conversation.
    /// That successful handoff uses ordinary paste + explicit confirmation, not direct IPC.
    func voiceInputTarget(for taskID: UInt64) -> VoiceTarget? {
        guard let pending = pendingReturn, pending.taskID == taskID else { return nil }
        return pending.voiceTarget
    }

    func shouldBlockVoiceStart(taskID: UInt64?, activity: DisplayVoiceActivity) -> Bool {
        guard activity == .idle || activity == .failed, let taskID else { return false }
        return voiceInputTarget(for: taskID) == .unresolvedDetail
    }

    /// Returns true when navigation revokes host input ownership. Keep the
    /// return identity until ReturnHostSession arrives, even if navigation wins the race.
    @discardableResult
    mutating func observeNavigation(_ state: DisplayNavigationState) -> Bool {
        guard var pending = pendingReturn, pending.navigationCurrent else { return false }
        if state.page != .detail || state.detailTaskID != pending.taskID {
            pending.navigationCurrent = false
        }
        // Keep the return anchor: LIST navigation can arrive before ReturnHostSession.
        pendingReturn = pending
        return !pending.navigationCurrent
    }

    /// Match the handoff identity independently of scroll permission: navigation
    /// may already have revoked input before the explicit return reaches Mac.
    /// A return only ends the open it names: same task, same operation number.
    /// The return may arrive with any snapshot sequence the device applied since the handoff.
    mutating func requestReturn(_ action: ScreenSemanticInteractionAction) -> Effect? {
        guard var pending = pendingReturn, pending.taskID == action.taskID,
              pending.action.operationNumber == action.operationNumber else { return nil }
        switch pending.phase {
        case .failed:
            pendingReturn = nil
            return .idle
        case .opening, .returning:
            pending.phase = .returning
            pendingReturn = pending
            return .idle
        case .taken:
            pendingReturn = nil
            return .restore(pending.processIdentifier)
        }
    }

    mutating func reset() { pendingReturn = nil }
}
