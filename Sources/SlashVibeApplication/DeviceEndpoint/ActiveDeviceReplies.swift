import SlashVibeDeviceProtocols

/// Direct requests to the physical Screen. Their replies carry the runtime's binding number, which is not the one the
/// registry holds once the simulated device has held the endpoint, so they are renumbered like the forwarded streams.
extension ActiveDeviceEndpoint {
    public func renumbering(_ inspector: any ScreenFirmwareDeviceInspector) -> any ScreenFirmwareDeviceInspector {
        RenumberedScreenInspector(endpoint: self, inspector: inspector)
    }
}

private struct RenumberedScreenInspector: ScreenFirmwareDeviceInspector {
    let endpoint: ActiveDeviceEndpoint
    let inspector: any ScreenFirmwareDeviceInspector

    func inspectCurrentDevice() async throws -> ScreenFirmwareDeviceObservation {
        var observation = try await inspector.inspectCurrentDevice()
        guard let generation = await endpoint.forwardedGeneration(observation.bindingGeneration) else {
            throw ScreenFirmwareDeviceInspectionError.deviceNotReady
        }
        observation.bindingGeneration = generation
        return observation
    }

    func queryRunningFirmwareVersion() async throws -> String {
        try await inspector.queryRunningFirmwareVersion()
    }
}
