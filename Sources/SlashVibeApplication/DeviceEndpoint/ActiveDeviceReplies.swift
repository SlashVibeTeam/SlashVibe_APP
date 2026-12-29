import SlashVibeDeviceProtocols

/// Direct requests to the physical Screen. The runtime's binding numbers are not the ones the registry holds once the
/// simulated device has held the endpoint, so replies are renumbered like the forwarded streams and the binding a request
/// names is renumbered back.
extension ActiveDeviceEndpoint {
    public func renumbering(_ inspector: any ScreenFirmwareDeviceInspector) -> any ScreenFirmwareDeviceInspector {
        RenumberedScreenInspector(endpoint: self, inspector: inspector)
    }

    public func renumbering(
        restarter: any ScreenFirmwareDeviceRestartPort
    ) -> any ScreenFirmwareDeviceRestartPort {
        RenumberedScreenRestarter(endpoint: self, restarter: restarter)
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

private struct RenumberedScreenRestarter: ScreenFirmwareDeviceRestartPort {
    let endpoint: ActiveDeviceEndpoint
    let restarter: any ScreenFirmwareDeviceRestartPort

    func restartCurrentDevice(expectedGeneration: EndpointBindingGeneration) async throws {
        guard let generation = await endpoint.runtimeGeneration(expectedGeneration) else {
            throw ScreenFirmwareDeviceRestartError.notSent
        }
        try await restarter.restartCurrentDevice(expectedGeneration: generation)
    }
}
