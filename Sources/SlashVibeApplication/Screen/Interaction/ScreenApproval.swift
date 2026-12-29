import SlashVibeDeviceProtocols
import SlashVibeDomain

/// A tool approval on the Screen offers one decision per option. The option key ties a rendered option
/// to its decision, so the display order of the options never decides what is sent.
enum ScreenApproval {
    struct Option {
        let decision: ApprovalDecision
        let key: String
        let label: String
    }

    /// In display order. The Screen requests no persistent grant: allow covers this request only.
    static let options: [Option] = [
        Option(decision: .approve, key: "allow-once", label: "Allow"),
        Option(decision: .deny, key: "deny", label: "Deny"),
    ]

    static func interactionOptions(waitingID: UInt64) -> [TaskCardInteractionOptionSnapshot] {
        options.map { option in
            TaskCardInteractionOptionSnapshot(
                id: TaskCardInteractionIdentifiers.optionID(waitingID: waitingID, optionKey: option.key),
                label: option.label,
                kind: .normal
            )
        }
    }

    /// The decision of the option the device reported; nil for an option this surface does not offer.
    static func decision(forOptionID optionID: UInt64, waitingID: UInt64) -> ApprovalDecision? {
        options.first { option in
            TaskCardInteractionIdentifiers.optionID(waitingID: waitingID, optionKey: option.key) == optionID
        }?.decision
    }

    static func submission(
        for action: ScreenSemanticInteractionAction,
        rendered: TaskCardInteractionSnapshot,
        snapshot: AgentMonitorSnapshot
    ) -> ApprovalSubmission? {
        guard action.kind == .submitWaitingOption, action.waitingID == rendered.waitingID,
              action.dictationRound == nil,
              let selection = ScreenCoordinator.selection(from: action, rendered: rendered),
              selection.count == 1, let selectedOptionID = selection.first else { return nil }
        let matches = snapshot.presences.values.filter { presence in
            presence.currentMainTurn != nil && TaskCardInteractionIdentifiers.taskID(
                for: AgentTaskBoardProjection.cardID(for: presence.id)) == action.taskID
        }
        guard matches.count == 1, let presence = matches.first,
              let request = presence.inputInbox.pendingApprovals.first,
              AgentTaskBoardProjection.interaction(
                  for: presence, questionProgress: nil) == rendered,
              rendered.kind == .approval,
              let decision = decision(
                forOptionID: selectedOptionID, waitingID: rendered.waitingID) else { return nil }
        return try? ApprovalSubmission(request: request, decision: decision)
    }
}
