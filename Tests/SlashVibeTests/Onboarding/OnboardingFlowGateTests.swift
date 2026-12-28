import Testing
import SlashVibeApplication
import SlashVibeDeviceProtocols
@testable import SlashVibeApp

@Suite("OnboardingFlowGate")
struct OnboardingFlowGateTests {
    typealias Step = DeviceTutorialCoordinator.Step

    private func page(_ step: Step = .preparation, preview: Bool = false, signedIn: Bool = false,
                      skipped: Bool = false, passed: Bool = false) -> OnboardingFlowGate.PreparationPage? {
        OnboardingFlowGate.preparationPage(step: step, isPreview: preview, signedIn: signedIn,
                                           accountSkipped: skipped, permissionsPassed: passed)
    }

    @Test func setupAsksForTheAccountThenThePermissionsThenTheAgents() {
        #expect(OnboardingFlowGate.PreparationPage.allCases == [.account, .permissions, .agents])
        #expect(page() == .account)
        #expect(page(passed: true) == .account)
        #expect(page(signedIn: true) == .permissions)
        #expect(page(skipped: true) == .permissions)
        #expect(page(signedIn: true, passed: true) == .agents)
        #expect(page(skipped: true, passed: true) == .agents)
    }

    @Test func aResumedLessonShowsNoSetupPage() {
        for step in Step.allCases where step != .preparation {
            #expect(page(step) == nil)
            #expect(page(step, signedIn: true, passed: true) == nil)
        }
    }

    @Test func thePreviewStaysOnThePermissionPage() {
        #expect(page(preview: true) == .permissions)
        #expect(page(preview: true, signedIn: true, passed: true) == .permissions)
    }

    @Test(.bug(id: "onboarding-progress-stalls-on-first-pages",
               "The first five pages showed the same progress, so the bar looked stuck"))
    func progressMovesOnEveryPageAndEndsFull() {
        let setup = OnboardingFlowGate.PreparationPage.allCases.map {
            OnboardingFlowGate.progress(step: .preparation, page: $0)
        }
        let lessons = Step.allCases.filter { $0 != .preparation }.map {
            OnboardingFlowGate.progress(step: $0, page: nil)
        }
        let values = setup + lessons
        #expect(values[0] > 0)
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 < $1 })
        #expect(values.last == 1)
    }

    @Test func onlyThePermissionPageContinuesByItselfOnceEverythingIsThere() {
        func continues(_ page: OnboardingFlowGate.PreparationPage? = .permissions, permissions: Bool = true,
                       connected: Bool = true, active: Bool = true) -> Bool {
            OnboardingFlowGate.continuesAutomatically(page: page, allPermissions: permissions,
                                                      connectionConfirmed: connected, sceneActive: active)
        }
        #expect(continues())
        #expect(!continues(permissions: false))
        #expect(!continues(connected: false))
        #expect(!continues(active: false))
        #expect(!continues(.account))
        #expect(!continues(.agents))
        #expect(!continues(nil))
    }

    @Test func backFromTheAgentsPageNeverLandsOnAPageThatBouncesForward() {
        func target(permissions: Bool, connected: Bool, account: Bool) -> OnboardingFlowGate.PreparationPage? {
            OnboardingFlowGate.agentsBackTarget(allPermissions: permissions, connectionConfirmed: connected,
                                                returnsToAccount: account)
        }
        for account in [false, true] {
            #expect(target(permissions: false, connected: true, account: account) == .permissions)
            #expect(target(permissions: true, connected: false, account: account) == .permissions)
        }
        #expect(target(permissions: true, connected: true, account: true) == .account)
        #expect(target(permissions: true, connected: true, account: false) == nil)
    }

    @Test func nextStaysAvailableWithoutPermissionsOrDevice() {
        for step in Step.allCases where step != .complete {
            #expect(OnboardingFlowGate.canGoForward(step: step, isPreview: false))
        }
        #expect(!OnboardingFlowGate.canGoForward(step: .complete, isPreview: false))
    }

    @Test func lostDeviceAsksToReconnectBeforePermissions() {
        #expect(OnboardingFlowGate.notice(step: .scroll, isPreview: false,
            deviceReady: false, missingPermissions: true) == .reconnect)
        #expect(OnboardingFlowGate.notice(step: .voice, isPreview: false,
            deviceReady: true, missingPermissions: true) == .missingPermissions)
        #expect(OnboardingFlowGate.notice(step: .voice, isPreview: false,
            deviceReady: true, missingPermissions: false) == .none)
        for step in [Step.preparation, .complete] {
            #expect(OnboardingFlowGate.notice(step: step, isPreview: false,
                deviceReady: false, missingPermissions: true) == .none)
        }
        #expect(OnboardingFlowGate.notice(step: .voice, isPreview: true,
            deviceReady: false, missingPermissions: true) == .none)
    }

    @Test(.bug(id: "first-run-onboarding-waits-for-battery-on-simulated-device",
               "On first run with only a simulated device, the connection confirmation keeps waiting for the battery and onboarding cannot proceed"))
    func connectionConfirmedAcceptsALoopbackEndpointWithoutAPowerReading() {
        func confirmed(_ phase: ScreenConnectionPhase, loopback: Bool, verified: Bool) -> Bool {
            OnboardingFlowGate.connectionConfirmed(
                state: ScreenConnectionState(
                    phase: phase,
                    deviceInfo: ScreenDeviceInfo(
                        deviceID: "any", firmwareVersion: "any", transportKind: loopback ? .loopback : .cdc)),
                hasVerifiedDeviceCommunication: verified)
        }
        // The simulated device is inside the host process and has no battery to read: confirmed as soon as the endpoint is ready.
        #expect(confirmed(.ready, loopback: true, verified: false))
        #expect(!confirmed(.connecting, loopback: true, verified: false))
        // A real device still counts as communication verified only after the battery level is read.
        #expect(!confirmed(.ready, loopback: false, verified: false))
        #expect(confirmed(.ready, loopback: false, verified: true))
    }

    @Test func onlyVoiceWaitsForMicrophoneAndNoLessonWaitsForAccessibility() {
        func ready(_ step: Step, device: Bool = true, mic: Bool = true) -> Bool {
            OnboardingFlowGate.practiceReady(step: step, deviceReady: device, microphone: mic)
        }
        #expect(!ready(.scroll, device: false))
        #expect(ready(.scroll, mic: false))
        #expect(ready(.request, mic: false))
        #expect(!ready(.voice, mic: false))
        #expect(ready(.voice))
    }
}
