import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The same deflection can arrive as an event and as a diagnostic. Count one
/// source at a time. A direct joystick report supersedes diagnostic evidence.
struct TutorialPracticeInput {
    enum Action: Equatable {
        case ignored, consumed, scrollCount(Int), openConversation, cycleScenario(Int)
    }

    static let requiredScrolls = 3
    private enum Path { case physicalControl, hostScroll, diagnostics, joystick }
    private var path: Path?
    private var lastPhysicalPress: Date?
    private var scrollBegan: TimeInterval?
    private var joystickBegan: TimeInterval?
    private var lastDirection: PhysicalControlEventKind?
    private var joystickSample: TimeInterval?
    private var previous: ScreenDebugInputDiagnostics?
    private var diagnosticSample: TimeInterval?
    private var diagnosticDirection: UInt32?
    private var diagnosticHold: (start: TimeInterval, last: TimeInterval)?
    private var scenarioHold: (direction: UInt32, last: TimeInterval)?

    // Leaving detail interrupts timing, but does not prove the stick re-centered.
    mutating func pageChanged() {
        lastPhysicalPress = nil
        scrollBegan = nil
        joystickBegan = nil
        diagnosticHold = nil
    }

    mutating func resetDiagnostics() {
        previous = nil
        scenarioHold = nil
    }

    mutating func physicalPress(at time: Date, visible: Bool, count: Int) -> Action {
        if let lastPhysicalPress, time.timeIntervalSince(lastPhysicalPress) < 0.08 { return .consumed }
        lastPhysicalPress = time
        return visible ? record(.physicalControl, count: count) : .consumed
    }

    mutating func hostScroll(_ directive: HostScrollDirective, visible: Bool, count: Int, now: TimeInterval) -> Action {
        guard visible else { scrollBegan = nil; return .ignored }
        switch directive.direction {
        case .up, .down:
            guard directive.target?.taskID == TaskCardInteractionIdentifiers.taskID(for: "onboarding-A") else {
                scrollBegan = nil
                return .ignored
            }
            let starting = scrollBegan == nil
            scrollBegan = now
            return starting ? record(.hostScroll, count: count) : .consumed
        case .none:
            defer { scrollBegan = nil }
            guard let scrollBegan, now - scrollBegan >= 0.6 else { return .consumed }
            return record(.hostScroll, count: count, held: true)
        }
    }

    mutating func movedCursor(_ direction: PhysicalControlEventKind?) -> Bool {
        defer { lastDirection = direction }
        return direction != nil && direction != lastDirection
    }

    mutating func interruptJoystick() { joystickBegan = nil }

    mutating func joystick(
        _ direction: PhysicalControlEventKind?, sourceChanged: Bool, visible: Bool, count: Int, now: TimeInterval
    ) -> Action {
        guard now.isFinite, joystickSample.map({ now >= $0 }) ?? true else { return .ignored }
        joystickSample = now
        if sourceChanged {
            joystickBegan = nil
            lastDirection = nil
        }
        if direction == .switchBoardPrevious || direction == .switchBoardNext {
            joystickBegan = now
            let moved = movedCursor(direction)
            guard visible, moved || path == .diagnostics else { return .consumed }
            return record(.joystick, count: sourceChanged ? 0 : count)
        }
        // A hold has no renewal reports. Its duration is known on re-centering.
        defer { joystickBegan = nil; lastDirection = nil }
        if let joystickBegan, now - joystickBegan >= 0.6, visible {
            return record(.joystick, count: count, held: true)
        }
        if path == .diagnostics || (sourceChanged && path == .joystick) {
            path = .joystick
            return .scrollCount(0)
        }
        if path == nil { path = .joystick }
        return .consumed
    }

    /// Only a fresh counter exposes a new action. Firmware codes are LEFT=1,
    /// RIGHT=2, UP=3, DOWN=4 and STOP=6 (slashvibe_action_input_t).
    mutating func diagnostics(
        _ input: ScreenDebugInputDiagnostics, step: DeviceTutorialCoordinator.Step,
        visible: Bool, count: Int, now: TimeInterval
    ) -> Action {
        if step == .scroll {
            guard now.isFinite, diagnosticSample.map({ now >= $0 }) ?? true else { return .ignored }
            diagnosticSample = now
        }
        guard let baseline = previous, baseline.ready, input.ready, baseline.resets == input.resets else {
            previous = input
            diagnosticHold = nil
            diagnosticDirection = nil
            scenarioHold = nil
            return .ignored
        }
        guard input.submitted > baseline.submitted else { return .ignored }
        previous = input
        let direction = input.lastSubmitted
        switch step {
        case .openConversation:
            return direction == 2 && visible ? .openConversation : .ignored
        case .scenarios:
            guard direction == 1 || direction == 2 else { scenarioHold = nil; return .ignored }
            let held = scenarioHold.map { $0.direction == direction && now >= $0.last && now - $0.last < 0.65 }
            scenarioHold = (direction, now)
            return held == true ? .consumed : .cycleScenario(direction == 2 ? 1 : -1)
        case .scroll:
            guard visible else { diagnosticHold = nil; return .ignored }
            guard direction == 3 || direction == 4 else {
                diagnosticHold = nil
                diagnosticDirection = nil
                return .ignored
            }
            let changed = diagnosticDirection != direction
            diagnosticDirection = direction
            if !changed, let hold = diagnosticHold {
                let start = now - hold.last < 0.65 ? hold.start : now
                diagnosticHold = (start, now)
                return now - start >= 0.6 ? record(.diagnostics, count: count, held: true) : .consumed
            }
            diagnosticHold = (now, now)
            return changed ? record(.diagnostics, count: count) : .consumed
        default: return .ignored
        }
    }

    private mutating func record(_ source: Path, count: Int, held: Bool = false) -> Action {
        let replacesDiagnostics = source == .joystick && path == .diagnostics
        guard path == nil || path == source || replacesDiagnostics else { return .consumed }
        path = source
        return .scrollCount(held ? Self.requiredScrolls : (replacesDiagnostics ? 1 : count + 1))
    }
}
