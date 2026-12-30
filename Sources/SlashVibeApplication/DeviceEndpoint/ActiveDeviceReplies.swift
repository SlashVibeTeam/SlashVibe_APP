import SlashVibeDeviceProtocols

/// Direct requests to the physical Screen. The runtime's binding numbers are not the ones the registry holds once the
/// simulated device has held the endpoint, so replies are renumbered like the forwarded streams and the binding a request
/// names is renumbered back.
extension ActiveDeviceEndpoint {
    public func renumbering(_ inspector: any ScreenFirmwareDeviceInspector) -> any ScreenFirmwareDeviceInspector {
        RenumberedScreenInspector(endpoint: self, inspector: inspector)
    }

    public func renumbering(_ source: any TXBatterySource) -> any TXBatterySource {
        RenumberedBatterySource(endpoint: self, source: source)
    }

    public func renumbering(_ port: any ScreenLEDPort) -> any ScreenLEDPort {
        RenumberedLEDPort(endpoint: self, port: port)
    }

    public func renumbering(
        restarter: any ScreenFirmwareDeviceRestartPort
    ) -> any ScreenFirmwareDeviceRestartPort {
        RenumberedScreenRestarter(endpoint: self, restarter: restarter)
    }
}

private struct RenumberedBatterySource: TXBatterySource {
    let endpoint: ActiveDeviceEndpoint
    let source: any TXBatterySource

    func readTXBattery() async throws -> TXBatteryObservation {
        let reply = try await source.readTXBattery()
        guard let generation = await endpoint.forwardedGeneration(reply.bindingGeneration) else {
            throw ScreenDebugCommandError.unavailable
        }
        return TXBatteryObservation(battery: reply.battery, bindingGeneration: generation)
    }
}

private struct RenumberedLEDPort: ScreenLEDPort {
    let endpoint: ActiveDeviceEndpoint
    let port: any ScreenLEDPort

    func requestLED(enabled: Bool?) async throws -> ScreenLEDObservation {
        // The port writes to the physical Screen even while the simulated device stands in for it.
        guard !(await endpoint.simulatedDeviceHolds) else { throw ScreenLEDError.disconnected }
        let reply = try await port.requestLED(enabled: enabled)
        guard let generation = await endpoint.forwardedGeneration(reply.bindingGeneration) else {
            throw ScreenLEDError.disconnected
        }
        return ScreenLEDObservation(enabled: reply.enabled, bindingGeneration: generation)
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
