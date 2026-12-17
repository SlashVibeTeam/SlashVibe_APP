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
        var grouped: [UInt64: [TaskCardInteractionSnapshot]] = [:]
        for card in board?.cards ?? [] {
            guard let interaction = card.interaction else { continue }
            grouped[TaskCardInteractionIdentifiers.taskID(for: card.id), default: []].append(interaction)
        }
        let current = Dictionary(
            uniqueKeysWithValues: grouped.compactMap { taskID, interactions in
                interactions.count == 1 ? (taskID, interactions[0]) : nil
            }
        )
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

    func binding(for action: ScreenSemanticInteractionAction) -> TaskCardInteractionSnapshot? {
        guard let interaction = binding(forTaskID: action.taskID) else { return nil }
        guard interaction.waiting?.metadata != nil, action.operationNumber != 0 else { return interaction }
        guard let first = unchangedSince[action.taskID], let latestSequence,
              action.snapshotSequence >= first,
              action.snapshotSequence <= latestSequence else { return nil }
        return interaction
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
