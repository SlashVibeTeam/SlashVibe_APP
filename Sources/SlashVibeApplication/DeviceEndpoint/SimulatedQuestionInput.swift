import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The mirrored question keeps its keys until the host confirms this exact open.
/// A release still belongs to the press, even if dictation finished in between.
struct SimulatedQuestionInput {
    private struct Handoff {
        let action: ScreenSemanticInteractionAction
        var taken = false
    }
    private var handoff: Handoff?
    var opened: ScreenSemanticInteractionAction? { handoff?.action }

    mutating func open(_ action: ScreenSemanticInteractionAction) {
        handoff = Handoff(action: action)
    }

    mutating func settle(_ result: USBUserActionResult) {
        guard let opened, opened.operationNumber == result.operationNumber, opened.taskID == result.taskID else { return }
        if result.outcome == .succeeded { handoff?.taken = true }
        else { handoff = nil }
    }

    mutating func returnToQuestion() -> ScreenInboundEvent? {
        guard let opened else { return nil }
        handoff = nil
        return .semanticInteraction(.init(
            kind: .returnHostSession, taskID: opened.taskID, snapshotSequence: opened.snapshotSequence,
            operationNumber: opened.operationNumber))
    }

    func hostTarget(snapshot: UInt64?) -> USBInputReport.Target? {
        guard let handoff, handoff.taken else { return nil }
        return .init(taskID: handoff.action.taskID, snapshotNumber: snapshot ?? handoff.action.snapshotSequence)
    }

    mutating func joystick(_ direction: ScreenJoystickDirection, snapshot: UInt64?) -> ScreenInboundEvent? {
        if direction == .left { return returnToQuestion() }
        guard let target = hostTarget(snapshot: snapshot) else { return nil }
        let scroll: USBInputReport.HostScroll = switch direction {
        case .up: .up
        case .down: .down
        default: .none
        }
        return .hostScroll(.init(direction: scroll, target: scroll == .none ? nil : target))
    }

    enum Destination { case host, firmware, both, neither }
    private enum Owner { case waiting, voice }
    private var releaseOwners: [ScreenPhysicalInputKind: Owner] = [:]

    mutating func resetKeys() { releaseOwners.removeAll() }
    mutating func rejectVoicePress() { releaseOwners[.key1Up] = .waiting }
    mutating func consumeRejectedRelease() -> Bool { releaseOwners.removeValue(forKey: .key1Up) != nil }

    mutating func route(_ key: ScreenPhysicalInputKind, waiting: Bool, dictating: Bool) -> Destination {
        let release = key.released
        if key == .key2Down || key == .key3Down {
            guard releaseOwners[release] == nil else { return .neither }
            if dictating { releaseOwners[release] = .voice }
            else if waiting && handoff?.taken != true { releaseOwners[release] = .waiting }
        }
        guard let owner = releaseOwners[release] else { return handoff == nil ? .both : .host }
        if release == key { releaseOwners.removeValue(forKey: release) }
        if owner == .voice { return .host }
        return handoff == nil ? .firmware : .neither
    }
}
