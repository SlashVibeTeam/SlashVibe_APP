import SlashVibeDomain
import SlashVibeDeviceProtocols

enum ScreenApproval {
    static func submission(
        taskID: UInt64,
        selectedOptionID: UInt64,
        rendered: TaskCardInteractionSnapshot,
        snapshot: AgentMonitorSnapshot
    ) -> ApprovalSubmission? {
        let matches = snapshot.presences.values.filter { presence in
            presence.currentMainTurn != nil && TaskCardInteractionIdentifiers.taskID(
                for: AgentMonitorDisplayProjection.cardID(for: presence.id)) == taskID
        }
        guard matches.count == 1, let presence = matches.first,
              let request = presence.inputInbox.pendingApprovals.first,
              AgentMonitorDisplayProjection.interaction(
                  for: presence, questionProgress: nil,
                  canRespondToApprovals: true) == rendered,
              rendered.kind == .approval,
              let index = rendered.options.firstIndex(where: { $0.id == selectedOptionID }) else { return nil }
        // The two options on this surface are allow once and deny. Never request a persistent grant.
        return try? ApprovalSubmission(request: request, decision: index == 0 ? .approve : .deny)
    }
}
