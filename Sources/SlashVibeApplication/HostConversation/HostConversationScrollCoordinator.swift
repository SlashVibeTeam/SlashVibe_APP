import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Scrolls the conversation in the host application as the device requests. The device raises a request only when the joystick direction changes and does not report while held,
/// so there is no renewal here: return-to-center, page change, return to the conversation, or disconnect stop it via the corresponding input or navigation fact.
@MainActor
final class HostConversationScrollCoordinator {
    private struct Gesture {
        enum Phase { case waitingForHandoff, calibrating, moving }
        let taskID: UInt64
        var snapshotNumber: UInt64
        var direction: USBInputReport.HostScroll
        let anchor: JumpAnchor
        var phase = Phase.waitingForHandoff
        var terminal = false
    }
    private let automaticFrames: Bool
    private let port: any HostConversationScrollPort
    private let canScroll: @MainActor (UInt64) -> Bool
    private let log: @Sendable (String, LogLevel) -> Void
    private var gesture: Gesture?
    private var motion = HostConversationScrollMotion()
    private var frameTask: Task<Void, Never>?
    private var calibrationTask: Task<Result<JumpAnchor, HostConversationScrollError>, Never>?
    private var revision: UInt64 = 0

    init(port: any HostConversationScrollPort,
         canScroll: @escaping @MainActor (UInt64) -> Bool,
         log: @escaping @Sendable (String, LogLevel) -> Void,
         automaticFrames: Bool = true) {
        self.automaticFrames = automaticFrames
        self.port = port
        self.canScroll = canScroll
        self.log = log
    }

    deinit {
        frameTask?.cancel()
        calibrationTask?.cancel()
    }

    func calibrateAfterHandoff(for anchor: JumpAnchor) {
        calibrationTask?.cancel()
        calibrationTask = Task { [port, log] in
            guard !Task.isCancelled else { return .failure(.targetChanged) }
            do throws(HostConversationScrollError) {
                try await port.prepare(for: anchor)
                if !Task.isCancelled { log("host scroll calibrated after handoff", .info) }
                return .success(anchor)
            } catch {
                if !Task.isCancelled { log("host scroll calibration unavailable after handoff: \(error)", .warning) }
                return .failure(error)
            }
        }
    }

    func receive(_ directive: HostScrollDirective, anchor: JumpAnchor?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        switch directive.direction {
        case .none:
            // A scroll already started winds down with deceleration; one still waiting for takeover to complete is discarded and does not start.
            guard var current = gesture, !current.terminal else { return }
            current.terminal = true
            gesture = current
            switch current.phase {
            case .waitingForHandoff where !canScroll(current.taskID): cancelMotion()
            // Both edges may arrive before the first frame of an already admitted gesture.
            case .waitingForHandoff, .calibrating: break
            case .moving: motion.end(now: now)
            }
        case .up, .down:
            guard let target = directive.target else { return }
            if var current = gesture, !current.terminal, current.taskID == target.taskID {
                // Continue scrolling the same session: the device may have adopted a newer snapshot midway, and if the direction reverses the leftover of the old direction is dropped.
                current.snapshotNumber = target.snapshotNumber
                if current.direction != directive.direction, current.phase == .moving {
                    revision &+= 1
                    motion.begin(Self.direction(directive.direction), now: now)
                }
                current.direction = directive.direction
                gesture = current
                return
            }
            // A scroll of another session replaces the current one; if there is no usable takeover position, do not scroll.
            if gesture != nil { cancelMotion() }
            guard let anchor else {
                log("host scroll start rejected: handoff missing task=\(target.taskID) snapshot=\(target.snapshotNumber)", .warning)
                return
            }
            gesture = Gesture(
                taskID: target.taskID, snapshotNumber: target.snapshotNumber,
                direction: directive.direction, anchor: anchor)
            log("host scroll start admitted task=\(target.taskID) snapshot=\(target.snapshotNumber)", .info)
            startFrames()
        }
    }

    /// Return, new handoff or target loss fences the active gesture.
    func cancel() {
        calibrationTask?.cancel()
        calibrationTask = nil
        cancelMotion()
        port.resetTarget()
    }

    func resetSession() {
        cancel()
    }

    func tick(now: TimeInterval? = nil) async {
        guard let current = gesture else { return }
        guard canScroll(current.taskID) else {
            // A start can arrive while the OS jump is still completing. Keep the
            // gesture, but emit no movement until successful handoff grants access.
            if current.terminal || current.phase != .waitingForHandoff { cancelMotion() }
            return
        }
        let frame = revision
        do {
            if current.phase == .waitingForHandoff {
                gesture?.phase = .calibrating
                try await prepare(current, frame: frame)
                guard revision == frame, let latest = gesture else { return }
                guard canScroll(latest.taskID) else { cancelMotion(); return }
                log("host scroll target ready task=\(latest.taskID) snapshot=\(latest.snapshotNumber)", .info)
                gesture?.phase = .moving
                let start = now ?? ProcessInfo.processInfo.systemUptime
                motion.begin(Self.direction(latest.direction), now: start)
                if latest.terminal { motion.end(now: start) }
                return
            }
            guard current.phase == .moving else { return }
            let pixels = motion.advance(now: now ?? ProcessInfo.processInfo.systemUptime)
            if pixels != 0 {
                try await port.scroll(pixels: pixels) {
                    self.revision == frame && self.canScroll(current.taskID)
                }
                guard revision == frame else { return }
            }
            if !motion.isActive { cancelMotion() }
        } catch {
            guard revision == frame else { return }
            log("host conversation scroll stopped: \(error)", .warning)
            cancelMotion()
        }
    }

    private func prepare(_ current: Gesture, frame: UInt64) async throws(HostConversationScrollError) {
        if let calibrationTask {
            let result = await calibrationTask.value
            guard revision == frame, !calibrationTask.isCancelled, canScroll(current.taskID) else {
                throw .targetChanged
            }
            switch result {
            case .success(let anchor):
                guard anchor == current.anchor else { throw .targetChanged }
                self.calibrationTask = nil
                return
            case .failure(.targetChanged):
                // The window changed during handoff. A fresh lookup could bind this gesture
                // to a different conversation. Only a new handoff can replace this result.
                throw .targetChanged
            case .failure:
                self.calibrationTask = nil
            }
        }
        try await port.prepare(for: current.anchor)
    }

    private static func direction(_ direction: USBInputReport.HostScroll) -> HostConversationScrollMotion.Direction {
        direction == .up ? .up : .down
    }

    private func startFrames() {
        guard automaticFrames else { return }
        frameTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                do { try await Task.sleep(for: .milliseconds(16)) }
                catch { return }
            }
        }
    }

    private func cancelMotion() {
        revision &+= 1
        frameTask?.cancel()
        frameTask = nil
        gesture = nil
        motion.cancel()
        if calibrationTask == nil { port.clearTarget() }
    }
}
