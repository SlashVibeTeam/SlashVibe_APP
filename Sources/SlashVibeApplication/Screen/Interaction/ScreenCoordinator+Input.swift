import SlashVibeDeviceProtocols

extension ScreenCoordinator {
    /// The device's checkbox bitmap is resolved into stable option IDs by the send order of the published answer options; the simulated screen gives stable IDs directly.
    /// Returns nil when the bitmap is zero or references a position beyond the option count.
    nonisolated static func selection(
        from action: ScreenSemanticInteractionAction,
        rendered: TaskCardInteractionSnapshot
    ) -> Set<UInt64>? {
        let answerOptions = rendered.options.filter { $0.kind != .navigationBack }
        if let bitmap = action.choices {
            guard bitmap != 0 else { return nil }
            let allowedBits: UInt8 = answerOptions.count >= 8
                ? .max
                : (1 << UInt8(answerOptions.count)) - 1
            guard bitmap & ~allowedBits == 0 else { return nil }
            var selected: Set<UInt64> = []
            for (index, option) in answerOptions.enumerated() where bitmap & (1 << UInt8(index)) != 0 {
                selected.insert(option.id)
            }
            return selected.isEmpty ? nil : selected
        }
        guard action.optionID != 0,
              answerOptions.contains(where: { $0.id == action.optionID }) else { return nil }
        return [action.optionID]
    }

    nonisolated static func acceptsInboundObservation(
        _ observation: ScreenInboundObservation,
        policy: DeviceEndpointPolicy
    ) -> Bool {
        policy.expectedBindingGeneration == observation.bindingGeneration
            && policy.endpoint?.bindingGeneration == observation.bindingGeneration
            && policy.status != .disconnected
            && policy.status != .failed
    }
}
