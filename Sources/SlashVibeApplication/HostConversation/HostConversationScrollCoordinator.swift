import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// A hold has no renewals. Only a release, loss of control or a replacement ends it.
/// The owner supplies time and permission, and checks the revision again after each wait.
struct HostConversationScrollCoordinator {
    enum Input { case unchanged, start, stop, rejected }
    enum Frame: Equatable { case wait, prepare, send(Int), stop }

    private struct Gesture {
        enum Phase { case waitingForHandoff, calibrating, moving }
        let taskID: UInt64
        let anchor: JumpAnchor
        var direction: HostConversationScrollMotion.Direction
        var phase = Phase.waitingForHandoff
        var releasedAt: TimeInterval?
    }

    private var gesture: Gesture?
    private var motion = HostConversationScrollMotion()
    private(set) var revision: UInt64 = 0
    var taskID: UInt64? { gesture?.taskID }
    var anchor: JumpAnchor? { gesture?.anchor }

    mutating func receive(
        _ directive: HostScrollDirective, anchor: JumpAnchor?, allowed: Bool, now: TimeInterval
    ) -> Input {
        if directive.direction == .none {
            guard let current = gesture, current.releasedAt == nil else { return .unchanged }
            // A tap released before the host took over never starts. A tap admitted
            // before calibration finishes still gets its minimum displacement.
            if current.phase == .waitingForHandoff && !allowed {
                cancel()
                return .stop
            }
            gesture?.releasedAt = now
            if current.phase == .moving { motion.end(now: now) }
            return .unchanged
        }
        guard let target = directive.target else { return .unchanged }
        let direction: HostConversationScrollMotion.Direction = directive.direction == .up ? .up : .down
        if let current = gesture, current.releasedAt == nil, current.taskID == target.taskID {
            // The Screen can adopt a newer snapshot while the same key is held.
            if current.direction != direction {
                gesture?.direction = direction
                if current.phase == .moving {
                    revision &+= 1
                    motion.begin(direction, now: now)
                }
            }
            return .unchanged
        }
        cancel()
        guard let anchor else { return .rejected }
        gesture = Gesture(taskID: target.taskID, anchor: anchor, direction: direction)
        return .start
    }

    mutating func nextFrame(allowed: Bool, now: TimeInterval) -> Frame {
        guard let current = gesture else { return .wait }
        guard !expired(at: now) else { return .stop }
        guard allowed else {
            if current.phase == .waitingForHandoff && current.releasedAt == nil { return .wait }
            return .stop
        }
        switch current.phase {
        case .waitingForHandoff:
            gesture?.phase = .calibrating
            return .prepare
        case .calibrating:
            return .wait
        case .moving:
            let pixels = motion.advance(now: now)
            guard motion.isActive else { return .stop }
            return pixels == 0 ? .wait : .send(pixels)
        }
    }

    mutating func prepared(now: TimeInterval) {
        guard let current = gesture, current.phase == .calibrating else { return }
        gesture?.phase = .moving
        motion.begin(current.direction, now: now)
        if let release = current.releasedAt { motion.end(now: release) }
    }

    // Calibration and window validation must not restart a released gesture.
    func expired(at now: TimeInterval) -> Bool {
        guard let gesture, let release = gesture.releasedAt else { return false }
        if gesture.phase == .moving { return motion.hasEnded(at: now) }
        return now >= release + HostConversationScrollMotion.tapDuration
    }

    mutating func cancel() {
        revision &+= 1
        gesture = nil
        motion.cancel()
    }
}
