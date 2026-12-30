import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Task interaction binding table inside an applied publication: taskID → interaction snapshot.
///
/// New Waiting cards bind a bitmap to the published order of that interaction. Later publications
/// with unchanged interaction content can advance the screen without invalidating a user's intent.
struct PublishedInteractionBindings: Equatable {
    private(set) var interactionsByTaskID: [UInt64: TaskCardInteractionSnapshot] = [:]
    private var unchangedSince: [UInt64: UInt64] = [:]
    private var latestSequence: UInt64?

    mutating func record(_ board: TaskBoardSnapshot?, sequence: UInt64? = nil) {
        let grouped = Dictionary(grouping: board?.cards ?? []) {
            TaskCardInteractionIdentifiers.taskID(for: $0.id)
        }
        let current = grouped.compactMapValues { cards in
            cards.count == 1 ? cards[0].interaction : nil
        }
        if let sequence {
            unchangedSince = Dictionary(uniqueKeysWithValues: current.map { taskID, interaction in
                let prior = interactionsByTaskID[taskID] == interaction ? unchangedSince[taskID] : nil
                return (taskID, prior ?? sequence)
            })
        } else {
            unchangedSince.removeAll()
        }
        latestSequence = sequence
        interactionsByTaskID = current
    }

    func binding(forTaskID taskID: UInt64) -> TaskCardInteractionSnapshot? {
        interactionsByTaskID[taskID]
    }

    func binding(for detail: DisplayNavigationState) -> TaskCardInteractionSnapshot? {
        guard detail.page == .detail, detail.viewedSnapshotNumber != 0,
              shows(taskID: detail.detailTaskID, snapshotNumber: detail.viewedSnapshotNumber) else { return nil }
        return binding(forTaskID: detail.detailTaskID)
    }

    /// The interaction applied now, for a detail report that names this or an earlier applied snapshot. A commit can be
    /// handled before the report of a detail opened just ahead of it, so this is wider than `binding(for:)`.
    func latestBinding(for detail: DisplayNavigationState) -> TaskCardInteractionSnapshot? {
        guard detail.page == .detail, detail.viewedSnapshotNumber != 0,
              let latestSequence, detail.viewedSnapshotNumber <= latestSequence else { return nil }
        return binding(forTaskID: detail.detailTaskID)
    }

    func binding(for action: ScreenSemanticInteractionAction) -> TaskCardInteractionSnapshot? {
        guard let interaction = binding(forTaskID: action.taskID) else { return nil }
        // A legacy mirror sends a stable option ID. A bitmap always needs its applied order.
        guard interaction.waiting?.metadata != nil,
              action.operationNumber != 0 || action.choices != nil else { return interaction }
        guard shows(taskID: action.taskID, snapshotNumber: action.snapshotSequence) else { return nil }
        return interaction
    }

    func otherTarget(for candidate: USBInputReport.OtherCandidate) -> USBInputReport.Target? {
        guard candidate.round != 0, let latestSequence else { return nil }
        let matches = interactionsByTaskID.filter { _, interaction in
            interaction.kind == .waiting && interaction.waitingID == candidate.waitingID
                && interaction.options.contains { $0.id == candidate.optionID && $0.kind == .other }
        }
        guard matches.count == 1, let taskID = matches.first?.key else { return nil }
        return .init(taskID: taskID, snapshotNumber: latestSequence)
    }

    func shows(taskID: UInt64, snapshotNumber: UInt64) -> Bool {
        guard let first = unchangedSince[taskID], let latestSequence else { return false }
        return snapshotNumber >= first && snapshotNumber <= latestSequence
    }

    // Both the press and the completed dictation must still belong to this question.
    func shows(_ candidate: USBInputReport.OtherCandidate, on target: USBInputReport.Target?) -> Bool {
        guard let target, shows(taskID: target.taskID, snapshotNumber: target.snapshotNumber) else { return false }
        return otherTarget(for: candidate)?.taskID == target.taskID
    }

    func hasSelectableWaitingOptions(forTaskID taskID: UInt64) -> Bool {
        guard let interaction = binding(forTaskID: taskID) else { return false }
        return (interaction.kind == .waiting || interaction.kind == .approval) && !interaction.options.isEmpty
    }

    mutating func removeAll() {
        interactionsByTaskID.removeAll()
        unchangedSince.removeAll()
        latestSequence = nil
    }
}
