import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeApp

@Suite
@MainActor
struct ScreenFirmwareUpdateModelTests {
    // MARK: - Device reading invariants (across disconnects and OTA freeze)

    /// Readouts only accept real observations: frozen while OTA is shown, refreshed on the new state after closing; when a disconnect brings no new observation,
    /// the last observation and its timestamp are kept.
    @Test
    func settingsReadoutIsFrozenDuringOTAAndRefreshesAfterClosing() {
        var readout = DeviceFirmwareReadout()
        let old = ScreenConnectionState(phase: .ready,
            deviceInfo: .init(deviceID: "Screen-1", firmwareVersion: "1.2.0", transportKind: .cdc),
            updatedAt: Date(timeIntervalSince1970: 100))
        readout.receive(old, isFirmwarePresented: false)
        let initial = readout
        readout.receive(.disconnected, isFirmwarePresented: true)
        #expect(readout == initial)
        let restarted = ScreenConnectionState(phase: .ready,
            deviceInfo: .init(deviceID: "Screen-1", firmwareVersion: "1.3.0", transportKind: .cdc),
            updatedAt: Date(timeIntervalSince1970: 200))
        readout.receive(restarted, isFirmwarePresented: true)
        #expect(readout == initial)
        readout.receive(restarted, isFirmwarePresented: false)
        #expect(readout.isConnected)
        #expect(readout.info?.firmwareVersion == "1.3.0")
        readout.receive(.disconnected, isFirmwarePresented: false)
        #expect(!readout.isConnected)
        #expect(readout.info?.deviceID == "Screen-1")
        #expect(readout.info?.firmwareVersion == "1.3.0")
        #expect(readout.receivedAt == Date(timeIntervalSince1970: 200))
    }

    // MARK: - Model behavior: live read check / gate / one-click

    @Test(arguments: [DeviceFirmwareWorkflowPhase.preparing, .waitingForController, .installing])
    func activeWorkflowDoesNotOfferFailedTaskRecovery(phase: DeviceFirmwareWorkflowPhase) async {
        let coordinator = WorkflowModelDouble(phase: phase)
        let model = ScreenFirmwareUpdateModel(coordinator: coordinator,
            remoteFlow: RemoteFlowModelDouble(outcome: .busyDeferred), isServiceActive: { false })
        let subscription = Task { await model.start() }
        defer { subscription.cancel() }
        await waitHydrated(model)
        #expect(!model.uiState.canResetFailure)
        await model.execute(.resetFailed)
        #expect(await coordinator.resets == 0)
    }

    @Test(.bug(id: "explicit-reset-cleared-current-plan",
               "ending an unconfirmed task cleared an available plan as if the device confirmed the install"),
          arguments: [DeviceFirmwareWorkflowPhase.failed, .outcomeUnknown])
    func failedTaskHasAnExitThatRestoresTheInstallButton(phase: DeviceFirmwareWorkflowPhase) async {
        let coordinator = WorkflowModelDouble(phase: phase)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated)
        let model = ScreenFirmwareUpdateModel(coordinator: coordinator,
            remoteFlow: remote, isServiceActive: { true })
        await model.start()
        await waitUntil { model.uiState.snapshot.phase == phase }
        #expect(model.uiState.canResetFailure)
        // Ending a failed task falls back to the precondition segment: the install button recovers with the remote availability arbitration, and installation is not triggered automatically.
        await remote.settleUpdate()
        await waitUntil { model.uiState.remote.status == .update(setID: "s1", targets: [.p4]) }
        await model.execute(.resetFailed)
        await waitUntil { [model] in model.uiState.snapshot.phase == .idle }
        #expect(await coordinator.resets == 1)
        #expect(model.concludedInstallCheck == nil)
        #expect(model.uiState.canInstall)
        #expect(!model.uiState.canResetFailure)
        #expect(await remote.stageStarts == 0)
    }

    @Test
    func skippedTargetHintRequiresTheTargetToHaveAPendingUpdate() {
        var state = ScreenFirmwareUpdateUIState()
        state.snapshot.phase = .succeeded
        state.snapshot.unavailableTargets = [.tx, .rx]
        // Only skipped ends whose check arbitration is behind (an update is available) are prompted; TX is already latest or its version is unknown at check time.
        state.remote.status = .update(setID: "set", targets: [.rx])
        #expect(state.pendingSkippedTargets == [.rx])
        state.snapshot.unavailableTargets = [.tx]
        #expect(state.pendingSkippedTargets.isEmpty)
        // With no update arbitration (not checked / already latest / gate failed), no skipped end is prompted.
        state.remote.status = .upToDate
        #expect(state.pendingSkippedTargets.isEmpty)
    }

    @Test
    func screenOfflineLandsDeviceNotConnectedPhase() async {
        let workflow = WorkflowModelDouble()
        let remote = RemoteFlowModelDouble(
            outcome: .adjudicated, publishOnLive: .update(setID: "s1", targets: [.p4]),
            publishProbesOnLive: .screenOffline)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote, isServiceActive: { true })
        let subscription = Task { await model.start() }
        defer { subscription.cancel() }
        await waitHydrated(model)
        await waitUntil { [model] in
            !model.uiState.isChecking && model.uiState.remote.probes != nil
        }
        // A live read has happened and the screen is offline: the whole page shows "device not connected", and the owed arbitration is kept (the installable set is empty).
        #expect(await remote.liveCalls == 1)
        #expect(model.uiState.remote.probes == .screenOffline)
        #expect(model.uiState.phase == .deviceNotConnected)
        #expect(!model.uiState.canInstall)
        // Not checked is an independent phase: it is not checking (an undecided automatic first check is no longer an optimistic state).
        var ui = model.uiState
        ui.remote.status = .notChecked
        #expect(DeviceFirmwarePresentation.project(
            remote: ui.remote, workflow: ui.snapshot, isChecking: false, servicesActive: true) == .notChecked)
    }

    @Test
    func voiceDeferredKeepsNotCheckedWithHint() async {
        let workflow = WorkflowModelDouble()
        let remote = RemoteFlowModelDouble(outcome: .voiceDeferred)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote, isServiceActive: { true })
        let subscription = Task { await model.start() }
        defer { subscription.cancel() }
        await waitHydrated(model)
        await waitUntil { [model] in !model.uiState.isChecking && model.uiState.voiceDeferred }
        #expect(model.uiState.remote.status == .notChecked)
        #expect(model.uiState.phase == .notChecked)
        // Yielding does not count as failure: no error copy remains.
        #expect(model.uiState.actionErrorMessage == nil)
    }

    @Test
    func checkRunsOptimisticallyThenLandsAvailable() async {
        let workflow = WorkflowModelDouble()
        let remote = RemoteFlowModelDouble(outcome: .adjudicated)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote, isServiceActive: { true })
        let subscription = Task { await model.start() }
        defer { subscription.cancel() }
        await waitHydrated(model)
        // The first check (runCheck) is triggered automatically from notChecked: wait for it to settle.
        await waitUntil { [model] in
            !model.uiState.isChecking && model.uiState.remote.probes != nil
        }
        #expect(await remote.liveCalls == 1)
        #expect(model.uiState.remote.probes == onlineProbes())
        // The arbitration has an update and the owed end is connected: one-click is available.
        await remote.settleUpdate()
        await waitUntil { [model] in model.uiState.remote.status == .update(setID: "s1", targets: [.p4]) }
        #expect(model.uiState.phase == .available)
        #expect(model.uiState.canInstall)
    }

    @Test
    func oneClickDelegatesToStageAndStartAndCancellationStillRoutes() async throws {
        let workflow = WorkflowModelDouble()
        let remote = RemoteFlowModelDouble(outcome: .adjudicated)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote, isServiceActive: { true })
        let subscription = Task { await model.start() }
        defer { subscription.cancel() }
        await waitHydrated(model)
        await remote.settleUpdate()
        await waitUntil { [model] in
            if case .update = model.uiState.remote.status { return true }
            return false
        }
        // One-click goes through stageAndStart (triggered asynchronously, with staging suspended on the double's gate).
        await remote.beginHoldingStage()
        model.perform(.install)
        await waitUntil { [remote] in await remote.stageStarts >= 1 }
        // Staging in progress: it cannot be clicked repeatedly (the second click is stopped by canInstall).
        #expect(!model.uiState.canInstall)
        model.perform(.install)
        await remote.releaseStage()
        await waitUntil { [model] in model.uiState.remote.status == .upToDate }
        #expect(await remote.stageStarts == 1)
        // The workflow waiting phase can still be cancelled.
        await workflow.setPhase(.waitingForController)
        await waitUntil { [model] in model.uiState.snapshot.phase == .waitingForController }
        await model.execute(.cancelWaiting)
        #expect(await workflow.cancels == 1)
    }

    /// After the service recovers, recheck: the error from the previous round's failed action does not survive across checks (a success-state page leaves no red text).
    @Test
    func refreshClearsStaleActionErrorAfterStagingFailure() async throws {
        let workflow = WorkflowModelDouble()
        let remote = RemoteFlowModelDouble(outcome: .adjudicated)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote, isServiceActive: { true })
        let subscription = Task { await model.start() }
        defer { subscription.cancel() }
        await waitHydrated(model)
        await remote.settleUpdate()
        await waitUntil { [model] in model.uiState.phase == .available }

        await remote.setStageFailure(URLError(.timedOut))
        model.perform(.install)
        await waitUntil { [model] in model.uiState.actionErrorMessage != nil }
        guard case .failed = model.uiState.remote.status else {
            Issue.record("expected failed remote status after staging failure")
            return
        }

        await remote.settleUpdate()
        await model.execute(.refresh)
        #expect(model.uiState.actionErrorMessage == nil)
        await waitUntil { [model] in model.uiState.phase == .available }
    }

    /// Refreshing a failed task: reset the local failed state first and re-check only if the reset succeeds; if the reset fails, stay in the failed phase and surface the error.
    /// Neither path triggers an install automatically.
    @Test(arguments: [FailedResetOutcome.succeeds, .throwsBusy, .reportsFailure])
    func refreshResetsTheFailedWorkflowBeforeCheckingAgain(outcome: FailedResetOutcome) async {
        let workflow = WorkflowModelDouble(
            phase: .failed,
            resetFails: outcome != .succeeds,
            resetThrows: outcome == .throwsBusy
        )
        let remote = RemoteFlowModelDouble(outcome: .adjudicated,
            publishOnLive: .update(setID: "s1", targets: [.p4]))
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { false })
        await model.start()
        await waitUntil { model.uiState.snapshot.phase == .failed }

        await model.execute(.refresh)

        #expect(await workflow.resets == 1)
        switch outcome {
        case .succeeds:
            #expect(await remote.liveCalls == 1)
            await waitUntil { model.uiState.phase == .available }
            #expect(model.uiState.phase == .available)
            #expect(model.uiState.canInstall)
        case .throwsBusy:
            #expect(await remote.liveCalls == 0)
            #expect(model.uiState.phase == .failed)
            #expect(model.uiState.actionErrorMessage != nil)
            #expect(!model.uiState.isBusy)
        case .reportsFailure:
            #expect(await remote.liveCalls == 0)
            #expect(model.uiState.phase == .failed)
            #expect(model.uiState.snapshot.failure?.description == "Local reset failed")
            #expect(!model.uiState.isBusy)
        }
        #expect(await remote.stageStarts == 0)
    }

    @Test
    func refreshWaitsForResetAndIgnoresRepeatedRefresh() async {
        let workflow = WorkflowModelDouble(phase: .failed)
        await workflow.holdNextReset()
        let remote = RemoteFlowModelDouble(outcome: .adjudicated,
            publishOnLive: .upToDate)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { false })
        await model.start()
        await waitUntil { model.uiState.snapshot.phase == .failed }
        let refresh = Task { await model.execute(.refresh) }
        await waitUntil { await workflow.resets == 1 }

        #expect(model.uiState.isBusy)
        await model.execute(.refresh)
        #expect(await workflow.resets == 1)
        #expect(await remote.liveCalls == 0)
        await workflow.finishReset()
        await refresh.value

        #expect(await remote.liveCalls == 1)
        await waitUntil { model.uiState.phase == .upToDate }
        #expect(model.uiState.phase == .upToDate)
        #expect(await remote.stageStarts == 0)
    }

    @Test(.bug(id: "check-again-silent-while-rereading",
               "pressing Check again changed nothing on the page for several seconds"),
          arguments: [DeviceFirmwareWorkflowPhase.idle, .failed, .outcomeUnknown])
    func checkAgainShowsCheckingAtOnceAndASecondPressStartsNoOtherCheck(phase: DeviceFirmwareWorkflowPhase) async {
        let workflow = WorkflowModelDouble(phase: phase, requiresReconciliation: phase == .outcomeUnknown)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { false })
        await model.start()
        await waitUntil { model.uiState.snapshot.phase == phase }
        await workflow.holdNextRefresh()

        let check = Task { await model.execute(.refresh) }
        await waitUntil { await workflow.refreshes == 2 }

        #expect(model.uiState.phase == .checking)
        #expect(model.uiState.isBusy)
        await model.execute(.refresh)
        #expect(await workflow.refreshes == 2)
        await workflow.finishRefresh()
        await check.value
        #expect(await remote.liveCalls == 1)
    }

    @Test
    func refreshCannotDiscardUnknownInstallationOutcome() async {
        let workflow = WorkflowModelDouble(phase: .outcomeUnknown, requiresReconciliation: true)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated,
            publishOnLive: .upToDate)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { false })
        await model.start()
        await waitUntil { model.uiState.phase == .pendingRestart }

        await model.execute(.refresh)

        #expect(await workflow.resets == 0)
        #expect(model.uiState.phase == .pendingRestart)
        #expect(!model.uiState.canInstall)
        #expect(await remote.stageStarts == 0)
    }

    /// A refresh that finds the failure shows it and archives nothing; only the next Retry ends the task.
    @Test
    func retryEndsAFailureOnlyAfterThePageHasShownIt() async {
        let workflow = WorkflowModelDouble(phase: .outcomeUnknown, requiresReconciliation: true)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { false })
        await model.start()
        await waitUntil { model.uiState.phase == .pendingRestart }
        await workflow.findOnNextRefresh(.failed) { [model] in
            await eventuallyHolds { await model.uiState.snapshot.phase == .failed }
        }

        await model.execute(.refresh)

        #expect(await workflow.resets == 0)
        #expect(model.uiState.phase == .failed)
        await model.execute(.refresh)
        #expect(await workflow.resets == 1)
        #expect(await remote.stageStarts == 0)
    }

    /// The page still shows the old failure while the coordinator already knows the result is pending again.
    @Test
    func retryCannotArchiveAFailureThatNoLongerStands() async {
        let workflow = WorkflowModelDouble(phase: .failed)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { false })
        await model.start()
        await waitUntil { model.uiState.snapshot.phase == .failed }
        await workflow.findOnNextRefresh(.outcomeUnknown)

        await model.execute(.refresh)

        #expect(await workflow.resets == 0)
        #expect(await remote.stageStarts == 0)
    }

    /// The re-read found another failure than the one on the page, so the press was not about it.
    @Test
    func retryCannotArchiveAFailureThatReplacedTheOneOnThePage() async {
        let workflow = WorkflowModelDouble(phase: .failed)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { false })
        await model.start()
        await waitUntil { model.uiState.snapshot.phase == .failed }
        await workflow.findOnNextRefresh(.failed)

        await model.execute(.refresh)

        #expect(await workflow.resets == 0)
        #expect(await remote.stageStarts == 0)
    }

    /// Whatever the page holds when the record concludes predates the conclusion.
    @Test(.bug(id: "stale-plan-after-background-confirmation",
               "an update confirmed after reconnecting left the page offering it again with the old version"),
          arguments: [DeviceFirmwareRemotePlanStatus.staged, .notChecked,
                      .update(setID: "s1", targets: [.p4]), .upToDate])
    func aPendingResultThatConcludesByItselfIsCheckedAgain(held: DeviceFirmwareRemotePlanStatus) async {
        let workflow = WorkflowModelDouble(phase: .outcomeUnknown)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let service = ServiceSwitch()
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { service.isActive })
        await openBehindAnUnconfirmedInstall(model, workflow: workflow, remote: remote, service: service,
            holding: held)

        await workflow.setPhase(.idle)

        await waitUntil { model.uiState.phase == .upToDate }
        #expect(model.uiState.phase == .upToDate)
        #expect(!model.uiState.canInstall)
        #expect(await remote.liveCalls == 1)
    }

    @Test(.bug(id: "deferred-check-after-confirmation",
               "a confirmed update left only a disabled install button when the next live check had to wait"),
          arguments: [DeviceFirmwareLiveCheckOutcome.voiceDeferred, .busyDeferred],
          [DeviceFirmwareRemotePlanStatus.staged, .update(setID: "s1", targets: [.p4]), .upToDate])
    func aDeferredCheckAfterConfirmationLetsTheUserRefreshOnTheSamePage(
        outcome: DeviceFirmwareLiveCheckOutcome, held: DeviceFirmwareRemotePlanStatus
    ) async throws {
        let workflow = WorkflowModelDouble(phase: .outcomeUnknown)
        let remote = RemoteFlowModelDouble(outcome: outcome, publishOnLive: .upToDate)
        let service = ServiceSwitch()
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { service.isActive })
        await openBehindAnUnconfirmedInstall(model, workflow: workflow, remote: remote,
            service: service, holding: held)

        await workflow.setPhase(.idle)
        await waitUntil { model.concludedInstallCheck != nil }
        let check = try #require(model.concludedInstallCheck)
        await check.value

        #expect(model.uiState.phase == .notChecked)
        #expect(!model.uiState.isBusy)
        #expect(!model.uiState.canInstall)
        #expect(model.uiState.voiceDeferred == (outcome == .voiceDeferred))
        #expect(await remote.snapshot().status == .notChecked)

        await remote.allowLiveCheck()
        await model.execute(.refresh)
        #expect(await eventuallyHolds { await model.uiState.phase == .upToDate })
        #expect(!model.uiState.voiceDeferred)
        #expect(await remote.liveCalls == 2)
    }

    /// Its Screen came back: the versions held predate the answer.
    @Test
    func aRecordLeftToTheUserThatConcludesByItselfIsCheckedAgain() async {
        let workflow = WorkflowModelDouble()
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let service = ServiceSwitch()
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { service.isActive })
        await model.start()
        service.isActive = true
        await workflow.leaveRecordToTheUser()
        await waitUntil { model.uiState.snapshot.phase == .failed }

        await workflow.concludeRecord()

        await waitUntil { model.uiState.phase == .upToDate }
        #expect(model.uiState.phase == .upToDate)
        #expect(await remote.liveCalls == 1)
    }

    @Test
    func openingThePageOnARecordThatItsOwnReadConcludesChecksOnce() async {
        let workflow = WorkflowModelDouble(phase: .outcomeUnknown)
        await workflow.findOnNextRefresh(.idle)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { true })

        await model.start()

        await waitUntil { model.uiState.phase == .upToDate }
        #expect(model.uiState.phase == .upToDate)
        #expect(await remote.liveCalls == 1)
    }

    /// A rolled-back or unapplied install: the versions held predate it, and the failure is what the user has to read.
    @Test
    func aPendingResultThatConcludesAsFailedIsCheckedAgainWithTheFailureStillShown() async {
        let workflow = WorkflowModelDouble(phase: .outcomeUnknown)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let service = ServiceSwitch()
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { service.isActive })
        await openBehindAnUnconfirmedInstall(model, workflow: workflow, remote: remote, service: service)
        await workflow.holdNextRefresh()

        await workflow.setPhase(.failed, failure: "Rolled back")

        // Held at the check's re-read: opening the page was the first one.
        #expect(await eventuallyHolds { await workflow.refreshes == 2 })
        #expect(model.uiState.phase == .failed)
        #expect(model.uiState.snapshot.failure?.description == "Rolled back")
        #expect(model.uiState.isBusy)
        await workflow.finishRefresh()
        await model.concludedInstallCheck?.value
        #expect(await remote.liveCalls == 1)
        #expect(await workflow.resets == 0)
        #expect(await eventuallyHolds { await model.uiState.remote.status == .upToDate })
        #expect(model.uiState.phase == .failed)
        #expect(!model.uiState.isBusy)
    }

    /// The user's own check re-reads the workflow first, and that re-read is what concludes the pending result here.
    @Test(arguments: [DeviceFirmwareWorkflowPhase.idle, .failed])
    func aCheckTheUserStartedIsNotRepeatedByWhatItConcludes(conclusion: DeviceFirmwareWorkflowPhase) async {
        let workflow = WorkflowModelDouble(phase: .outcomeUnknown)
        let remote = RemoteFlowModelDouble(outcome: .adjudicated, publishOnLive: .upToDate)
        let service = ServiceSwitch()
        let model = ScreenFirmwareUpdateModel(coordinator: workflow, remoteFlow: remote,
            isServiceActive: { service.isActive })
        await openBehindAnUnconfirmedInstall(model, workflow: workflow, remote: remote, service: service)
        await workflow.findOnNextRefresh(conclusion) { [model] in
            // Holds the user's check at its re-read until the page has reacted to the conclusion.
            await eventuallyHolds { await model.concludedInstallCheck != nil }
            await model.concludedInstallCheck?.value
        }

        await model.execute(.refresh)

        #expect(await remote.liveCalls == 1)
    }

    /// A page showing an unconfirmed record and holding `held` as its verdict, with no live check made yet.
    private func openBehindAnUnconfirmedInstall(
        _ model: ScreenFirmwareUpdateModel, workflow: WorkflowModelDouble, remote: RemoteFlowModelDouble,
        service: ServiceSwitch, holding held: DeviceFirmwareRemotePlanStatus = .staged
    ) async {
        await model.start()
        await remote.settle(held)
        let phase = await workflow.snapshot().phase
        await waitUntil { model.uiState.remote.status == held && model.uiState.snapshot.phase == phase }
        #expect(model.uiState.remote.status == held)
        #expect(model.uiState.snapshot.phase == phase)
        service.isActive = true
    }

    private func onlineProbes() -> DeviceFirmwareProbes {
        .init(p4: .connected(P4FirmwareVersion(string: "1.2.0")),
              tx: .connected(TXFirmwareVersion(string: "1.1.0.100")),
              rx: .connected(RXFirmwareVersion(string: "1.0.0.37")))
    }

    private func waitHydrated(_ model: ScreenFirmwareUpdateModel) async {
        await waitUntil { [model] in model.uiState.isHydrated }
        #expect(model.uiState.isHydrated)
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Off while a test arranges the page, so opening it checks nothing yet.
@MainActor
private final class ServiceSwitch {
    var isActive = false
}

/// The three ways a failed-task reset settles: success, thrown error, non-throwing reported failure.
enum FailedResetOutcome: Sendable, Equatable {
    case succeeds
    case throwsBusy
    case reportsFailure
}

actor WorkflowModelDouble: DeviceFirmwareWorkflowCoordination {
    private var value = DeviceFirmwareWorkflowSnapshot()
    private var continuation: AsyncStream<DeviceFirmwareWorkflowSnapshot>.Continuation?
    var cancels = 0
    var resets = 0
    private(set) var refreshes = 0
    private var holdingRefresh = false
    private var refreshGate: CheckedContinuation<Void, Never>?
    private let resetFails: Bool
    private let resetThrows: Bool
    private var holdingReset = false
    private var resetGate: CheckedContinuation<Void, Never>?
    private var finding: (phase: DeviceFirmwareWorkflowPhase, delivered: (@Sendable () async -> Void)?)?
    init(targets: [DeviceFirmwareTarget] = [.rx], phase: DeviceFirmwareWorkflowPhase = .idle, resetFails: Bool = false, resetThrows: Bool = true, requiresReconciliation: Bool = false) {
        self.resetFails = resetFails
        self.resetThrows = resetThrows
        value.plannedTargets = targets; value.phase = phase
        if requiresReconciliation {
            value.failure = .init(description: "Installation result unknown", requiresReconciliation: true)
        }
    }
    func snapshot() -> DeviceFirmwareWorkflowSnapshot { value }
    func refresh() async {
        refreshes += 1
        if holdingRefresh {
            holdingRefresh = false
            await withCheckedContinuation { refreshGate = $0 }
        }
        guard let finding else { return }
        self.finding = nil
        value.phase = finding.phase
        value.failure = .init(description: "Found by refresh",
            requiresReconciliation: finding.phase == .outcomeUnknown)
        guard let delivered = finding.delivered else { return }
        continuation?.yield(value)
        await delivered()
    }
    /// What the next refresh finds. With `delivered` the page receives it before refresh returns; without it the page
    /// is left behind the coordinator, as a lagging stream leaves it.
    func findOnNextRefresh(_ phase: DeviceFirmwareWorkflowPhase,
                           delivered: (@Sendable () async -> Void)? = nil) {
        finding = (phase, delivered)
    }
    func makeSnapshotStream() -> AsyncStream<DeviceFirmwareWorkflowSnapshot> {
        AsyncStream { continuation in self.continuation = continuation; continuation.yield(value) }
    }
    func cancelWaiting() { cancels += 1; value.phase = .idle; continuation?.yield(value) }
    func reconcile() {}
    func resetFailedUpdate() async throws {
        resets += 1
        if holdingReset { await withCheckedContinuation { resetGate = $0 } }
        if resetFails {
            if resetThrows { throw DeviceFirmwareUpdateError.busy }
            value.failure = .init(description: "Local reset failed", requiresReconciliation: false)
            continuation?.yield(value)
            return
        }
        value.phase = .idle
        continuation?.yield(value)
    }
    func holdNextRefresh() { holdingRefresh = true }
    func finishRefresh() { refreshGate?.resume(); refreshGate = nil }
    func holdNextReset() { holdingReset = true }
    func finishReset() { resetGate?.resume(); resetGate = nil; holdingReset = false }
    func leaveRecordToTheUser() {
        value.phase = .failed
        value.failure = .init(description: "Left to the user", requiresReconciliation: false,
            diagnostic: String(reflecting: DeviceFirmwareUpdateError.activationUnattributable("no identity")))
        continuation?.yield(value)
    }
    func concludeRecord() {
        value.phase = .idle
        value.failure = nil
        continuation?.yield(value)
    }
    func setPhase(_ phase: DeviceFirmwareWorkflowPhase, failure: String? = nil) {
        value.phase = phase
        if let failure {
            value.failure = .init(description: failure, requiresReconciliation: false)
        }
        continuation?.yield(value)
    }
}

actor RemoteFlowModelDouble: DeviceFirmwareRemoteFlowCoordination {
    private var value = DeviceFirmwareRemotePlanSnapshot()
    private var continuation: AsyncStream<DeviceFirmwareRemotePlanSnapshot>.Continuation?
    private var outcome: DeviceFirmwareLiveCheckOutcome
    /// The arbitration published along with refreshLive settling (simulating the snapshot event the real flow commits).
    private let publishOnLive: DeviceFirmwareRemotePlanStatus?
    private let publishProbesOnLive: DeviceFirmwareProbes?
    private var holdingStage = false
    private var stageFailure: (any Error)?
    private(set) var liveCalls = 0
    private(set) var stageStarts = 0

    init(outcome: DeviceFirmwareLiveCheckOutcome,
         publishOnLive: DeviceFirmwareRemotePlanStatus? = nil,
         publishProbesOnLive: DeviceFirmwareProbes? = nil) {
        self.outcome = outcome
        self.publishOnLive = publishOnLive
        self.publishProbesOnLive = publishProbesOnLive
    }

    func refresh() {}
    func discardPlanAfterConfirmation() {
        value = DeviceFirmwareRemotePlanSnapshot()
        continuation?.yield(value)
    }
    func allowLiveCheck() { outcome = .adjudicated }
    func refreshLive() -> DeviceFirmwareLiveCheckOutcome {
        liveCalls += 1
        guard outcome == .adjudicated else { return outcome }
        // Consistent with the real flow: a live read always produces a connection snapshot (when not explicitly specified, all three ends are online).
        value.probes = publishProbesOnLive ?? DeviceFirmwareProbes(
            p4: .connected(P4FirmwareVersion(string: "1.2.0")),
            tx: .connected(TXFirmwareVersion(string: "1.1.0.100")),
            rx: .connected(RXFirmwareVersion(string: "1.0.0.37")))
        if let publishOnLive {
            value.status = publishOnLive
        }
        continuation?.yield(value)
        return outcome
    }
    func snapshot() -> DeviceFirmwareRemotePlanSnapshot { value }
    func makeSnapshotStream() -> AsyncStream<DeviceFirmwareRemotePlanSnapshot> {
        AsyncStream { continuation in self.continuation = continuation; continuation.yield(self.value) }
    }
    func stageAndStart() async throws {
        stageStarts += 1
        // Consistent with the real flow: entering staging publishes a .staging snapshot (the UI disables repeated clicks accordingly).
        value.status = .staging
        continuation?.yield(value)
        if let stageFailure {
            var failed = value
            failed.status = .failed(description: stageFailure.localizedDescription, retryable: true)
            value = failed
            continuation?.yield(failed)
            throw stageFailure
        }
        while holdingStage {
            try await Task.sleep(for: .milliseconds(10))
        }
        var done = value
        done.status = .upToDate
        done.plan = nil
        value = done
        continuation?.yield(done)
    }
    func settleUpdate() {
        value.status = .update(setID: "s1", targets: [.p4])
        continuation?.yield(value)
    }
    func settle(_ status: DeviceFirmwareRemotePlanStatus) {
        value.status = status
        continuation?.yield(value)
    }
    func setStageFailure(_ error: (any Error)?) {
        stageFailure = error
    }
    func beginHoldingStage() {
        holdingStage = true
    }
    func releaseStage() {
        holdingStage = false
    }
}
