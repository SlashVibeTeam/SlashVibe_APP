import SlashVibeDeviceProtocols
import SlashVibeDomain

extension ScreenUserActionResultPort {
    /// Results are independent, matched by operation number. The transport checks
    /// the binding again at write time, even if the host window has since closed.
    func reportOutcome(
        _ action: ScreenSemanticInteractionAction,
        _ outcome: USBUserActionResult.Outcome,
        bindingGeneration: EndpointBindingGeneration?,
        log: @escaping @Sendable (String, LogLevel) -> Void
    ) {
        guard let kind = action.kind.resultKind, action.operationNumber != 0, let bindingGeneration else { return }
        let result = USBUserActionResult(
            kind: kind, operationNumber: action.operationNumber, taskID: action.taskID, outcome: outcome)
        Task {
            do {
                try await sendUserActionResult(result, expectedGeneration: bindingGeneration)
            } catch {
                log("failed to report Screen action outcome: \(error)", .warning)
            }
        }
    }
}
