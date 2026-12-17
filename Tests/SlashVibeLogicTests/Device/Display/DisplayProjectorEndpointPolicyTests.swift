import Foundation
@testable import SlashVibeApplication
import SlashVibeDomain
@testable import SlashVibeDeviceProtocols
import Testing

@Suite
struct DisplayProjectorEndpointPolicyTests {
    @Test
    func voiceActivityDoesNotChangeTheBoardPage() {
        let projected = DefaultDisplayProjector().project(
            sequence: 8,
            input: DisplayProjectionInput(
                preferredPage: .glance,
                endpointStatus: .ready,
                taskBoard: TaskBoardSnapshot(cards: [TaskCardSnapshot(
                    id: "task",
                    providerCode: .codexApp,
                    title: "Task",
                    boardState: .run,
                    progressText: "Working"
                )]),
                voiceState: .recording,
                audioLevelWindow: [],
            ),
            generatedAt: Date(timeIntervalSince1970: 1)
        )

        #expect(projected.snapshot?.mode == .multiTaskBoard)
        #expect(projected.page.active == .glance)
        #expect(projected.audio.isPushToTalkActive)
    }

    @Test
    func anEmptyBoardStillPublishesTokenMetricsButAFaultPageDoesNot() {
        let metrics = TokenMetricsSnapshot(providers: [
            TokenProviderMetricSnapshot(
                tokenID: 1, provider: .codexApp, name: "Codex", collapsedValue: 12,
                expandedPrimaryValue: 12, expandedSecondaryValue: 34, unit: "%", dataSource: "usage"
            )
        ], selectedIndex: 0)
        var input = projectionInput(endpointStatus: .ready)
        input.taskBoard.tokenMetrics = metrics
        let projector = DefaultDisplayProjector()
        let now = Date(timeIntervalSince1970: 1)
        let blank = projector.project(sequence: 1, input: input, generatedAt: now)
        #expect(blank.snapshot?.mode == .blank)
        #expect(blank.snapshot?.tokenMetrics == metrics)

        input.endpointStatus = .failed
        let fault = projector.project(sequence: 2, input: input, generatedAt: now)
        #expect(fault.snapshot?.mode == .fault)
        #expect(fault.snapshot?.taskBoard == nil)
        #expect(fault.snapshot?.tokenMetrics == nil)
        #expect(fault.snapshot?.fault == fault.fault)
    }

    @Test
    func voiceLifecycleUsesExistingScreenPresentationPhases() {
        let cases: [(DisplayVoiceActivity, String, Bool)] = [
            (.idle, "idle", false),
            (.preparing, "listening", true),
            (.connecting, "listening", true),
            (.recording, "recording", true),
            (.finalizing, "finalizing", true),
            (.failed, "failed", false),
        ]

        for (voiceState, expectedState, expectedPushToTalk) in cases {
            let projected = DefaultDisplayProjector().project(
                sequence: 9,
                input: DisplayProjectionInput(
                    preferredPage: .glance,
                    endpointStatus: .ready,
                    voiceState: voiceState,
                    audioLevelWindow: []
                ),
                generatedAt: Date(timeIntervalSince1970: 1)
            )

            #expect(projected.snapshot?.waveform?.recordingState == expectedState)
            #expect(projected.audio.isPushToTalkActive == expectedPushToTalk)
        }
    }

    @Test
    func endpointStatusProducesConsistentBusinessConnectionState() {
        let cases: [(DeviceEndpointStatus, ScreenConnectionPhase, Bool, Bool)] = [
            (.ready, .ready, true, false),
            (.degraded, .degraded, false, true),
            (.failed, .failed, false, true),
            (.disconnected, .disconnected, false, false),
        ]

        for (status, expectedPhase, expectedHostConnected, expectsLinkFault) in cases {
            let output = DefaultDisplayProjector().project(
                sequence: 1,
                input: projectionInput(endpointStatus: status),
                generatedAt: Date(timeIntervalSince1970: 1)
            )

            #expect(output.connection.phase == expectedPhase)
            #expect(output.connection.hostConnected == expectedHostConnected)
            #expect(
                (output.fault?.title == "Display link degraded")
                    == expectsLinkFault
            )
        }
    }

    private func projectionInput(endpointStatus: DeviceEndpointStatus) -> DisplayProjectionInput {
        DisplayProjectionInput(
            endpointStatus: endpointStatus,
            voiceState: .idle,
            audioLevelWindow: []
        )
    }
}
