import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeApplication

@Suite("Problem report firmware version")
struct ProblemReportFirmwareVersionTests {
    @Test(arguments: [
        (ScreenConnectionPhase.ready, "1.4.0", ScreenTransportKind.cdc, "1.4.0" as String?),
        (.disconnected, "1.4.0", .cdc, nil),
        (.ready, "unknown", .cdc, nil),
        (.ready, "", .cdc, nil),
        (.ready, "mirror", .loopback, nil),
    ])
    func onlyAConnectedDeviceHasOne(
        phase: ScreenConnectionPhase, version: String, transport: ScreenTransportKind, expected: String?
    ) {
        let state = ScreenConnectionState(
            phase: phase, deviceInfo: ScreenDeviceInfo(firmwareVersion: version, transportKind: transport))

        #expect(state.reportedFirmwareVersion == expected)
    }
}
