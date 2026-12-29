import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Shared UI / CLI entry point. P4 keeps its existing activation implementation.
public actor DeviceFirmwareUpdateCoordinator: DeviceFirmwareWorkflowPort {
    private let controller: any ControllerUSBSource
    private let screen: ScreenFirmwareUpdateCoordinator
    private let screenInspector: any ScreenFirmwareImageInspector
    private let micInspector: any MicFirmwareImageInspector
    private let provider: any MicFirmwareSessionStarter
    private let journal: any MicFirmwareActivationJournalStore
    private let stableDuration: Duration
    private let confirmationTimeout: @Sendable (DeviceFirmwareTarget) -> Duration
    private let confirmationPollInterval: Duration
    private let pendingCheck: MicFirmwareActivationCheck
    private let log: @Sendable (String, LogLevel) -> Void
    private var busy = false
    /// The check of the pending record under way; its value is true when a status goes on as if no record had been pending.
    private var conclusion: Task<Bool, any Error>?
    private var current = DeviceFirmwareUpdateSnapshot(target: .p4)
    private let snapshots = AsyncStreamFanout<DeviceFirmwareUpdateSnapshot>(retainsLatest: true)

    public init(screen: ScreenFirmwareUpdateCoordinator,
                controller: any ControllerUSBSource,
                screenInspector: any ScreenFirmwareImageInspector,
                micInspector: any MicFirmwareImageInspector,
                provider: any MicFirmwareSessionStarter,
                journal: any MicFirmwareActivationJournalStore,
                lightQueries: any DeviceLightMaintenanceSource,
                currentScreenEndpoint: @escaping @Sendable () async -> DeviceEndpointSnapshot?,
                isVoiceBusy: @escaping @Sendable () async -> Bool,
                stableDuration: Duration = .seconds(12),
                confirmationTimeout: @escaping @Sendable (DeviceFirmwareTarget) -> Duration = { $0 == .tx ? .seconds(90) : .seconds(45) },
                confirmationPollInterval: Duration = .milliseconds(500),
                pendingCheckSettleTimeout: Duration = .seconds(5),
                log: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }) {
        self.log = log
        self.controller = controller
        self.screen = screen
        self.screenInspector = screenInspector
        self.micInspector = micInspector
        self.provider = provider
        self.journal = journal
        self.stableDuration = stableDuration
        self.confirmationTimeout = confirmationTimeout
        self.confirmationPollInterval = confirmationPollInterval
        pendingCheck = .init(lightQueries: lightQueries, currentScreenEndpoint: currentScreenEndpoint,
                             isVoiceBusy: isVoiceBusy, stableDuration: stableDuration,
                             settleTimeout: pendingCheckSettleTimeout, pollInterval: confirmationPollInterval)
        snapshots.yield(current)
    }

    public func snapshot() -> DeviceFirmwareUpdateSnapshot { current }

    /// Only ends the local failed task and keeps the original P4/RX/TX records; sends no BEGIN, END or restart.
    public func resetFailedUpdate() async throws {
        guard !busy else { throw DeviceFirmwareUpdateError.busy }
        busy = true
        defer { busy = false }
        do {
            try await screen.resetFailedUpdate()
            try await journal.archiveFailedUpdate()
            commit(.init(target: .p4))
        } catch {
            let pending: Bool
            do { pending = try await journal.load() != nil }
            catch { pending = true }
            let screenPending = await screen.snapshot().failure?.requiresReconciliation == true
            fail(error, unresolved: pending || screenPending)
            throw error
        }
    }

    public func makeSnapshotStream() -> AsyncStream<DeviceFirmwareUpdateSnapshot> {
        snapshots.subscribe(.bufferingNewest(1))
    }

    public func status(target: DeviceFirmwareTarget) async throws -> DeviceFirmwareUpdateSnapshot {
        _ = try await statusUnlessHeld(target: target)
        return current
    }

    public func statusUnlessHeld(target: DeviceFirmwareTarget) async throws -> DeviceFirmwareUpdateSnapshot? {
        // Another operation owns the state, except the check of the pending record, which is waited for.
        if busy, conclusion == nil { return nil }
        guard try await concludePendingRecord() else { return busy ? nil : current }
        if busy { return nil }
        if target == .p4 {
            let refresh = await screen.refreshActivation()
            if busy { return nil }
            var value = current.target == .p4 ? current : DeviceFirmwareUpdateSnapshot(target: .p4)
            applyScreen(refresh.snapshot, to: &value)
            commit(value)
            guard refresh.didRead else { return nil }
        } else if current.target != target || current.phase == .outcomeUnknown {
            commit(.init(target: target))
        }
        return current
    }

    /// Concludes a pending TX/RX record, reading the device only when it can answer for the record. One check runs at a
    /// time and every caller meanwhile takes its conclusion, so none goes on to query the device while the check is reading
    /// it. False when the record still blocks, the update was found not applied, or another operation holds the coordinator.
    private func concludePendingRecord() async throws -> Bool {
        if let conclusion { return try await conclusion.value }
        let pending = try await journal.load()
        // A check may have started during the load, and it may already have resolved the record that was read.
        if let conclusion { return try await conclusion.value }
        if busy { return false }
        guard let pending else { return true }
        busy = true
        let check = Task {
            defer { busy = false; conclusion = nil }
            return try await conclude(pending)
        }
        conclusion = check
        return try await check.value
    }

    private func conclude(_ record: MicFirmwareActivationRecord) async throws -> Bool {
        var value = DeviceFirmwareUpdateSnapshot(target: record.image.target, phase: .outcomeUnknown,
            operationID: record.operationID, image: record.image)
        // Only the user can end such a record, so it is never announced as pending first: every ask gets the same answer.
        if let failure = await pendingCheck.unattributable(record) {
            value.phase = .failed
            value.failure = failure
            commit(value)
            return false
        }
        let pendingDescription = DeviceFirmwareUpdateError.unresolvedActivation.localizedDescription
        value.failure = .init(description: pendingDescription, requiresReconciliation: true)
        // Committed before the first read: a status asked meanwhile returns this, never idle.
        commit(value)
        switch await pendingCheck.verdict(for: record) {
        case .installed:
            // A record that cannot be cleared still blocks; `resolve` has published and logged why.
            do { try await resolve(record) } catch { return false }
            return true
        case .notApplied(let observation):
            do { try await resolve(record) } catch { return false }
            let error = DeviceFirmwareUpdateError.updateNotApplied(
                target: record.image.target, runningRevision: observation.revision)
            value.phase = .failed
            value.observation = observation
            value.failure = .init(description: error.localizedDescription, requiresReconciliation: false,
                                  diagnostic: String(reflecting: error))
        case .unknown(let reason):
            value.failure = .init(description: pendingDescription, requiresReconciliation: true, diagnostic: reason)
        }
        commit(value)
        return false
    }

    /// Batch entry points: the workflow hands each target the staged package of the batch it is running.
    public func preflight(target: DeviceFirmwareTarget, files: StagedDeviceFirmwareFiles) async throws -> DeviceFirmwareImageMetadata {
        try await preflight(target: target, imageURL: files.imageURL,
            manifestURL: files.manifestURL)
    }

    public func install(target: DeviceFirmwareTarget, files: StagedDeviceFirmwareFiles,
                        workflowID: UUID? = nil) async throws -> DeviceFirmwareUpdateSnapshot {
        try await install(target: target, imageURL: files.imageURL,
            manifestURL: files.manifestURL, workflowID: workflowID)
    }

    public func preflight(target: DeviceFirmwareTarget, imageURL: URL, manifestURL: URL? = nil) async throws -> DeviceFirmwareImageMetadata {
        guard !busy else { throw DeviceFirmwareUpdateError.busy }
        try validatePaths(imageURL: imageURL, manifestURL: manifestURL)
        if target == .p4 {
            let image = try screenInspector.inspectImage(at: imageURL, manifestURL: manifestURL)
            try image.metadata.requireInstallableLayout()
            return Self.deviceFirmwareImageMetadata(from: image.metadata)
        }
        return try micInspector.inspect(target: target, imageURL: imageURL, manifestURL: manifestURL).metadata
    }

    public func inspect(target: DeviceFirmwareTarget, workflowID: UUID? = nil) async throws -> DeviceFirmwareUpdateSnapshot {
        try reserve(target)
        defer { busy = false }
        do {
            var result = current
            if target == .p4 { result.inspection = try await screen.inspectCurrentDevice(workflowID: workflowID) }
            else {
                result.observation = try await screen.withPeripheralMaintenance(workflowID: workflowID) { [self] in
                    let session = try await provider.acquire(target: target)
                    do { let value = try await session.query(); await session.release(); return value }
                    catch { await session.release(); throw error }
                }
            }
            result.phase = .idle
            commit(result)
            // Inspection alone never resolves or hides an unresolved END.
            if let pending = try await journal.load() {
                var pendingState = current
                pendingState.phase = .outcomeUnknown
                pendingState.failure = .init(description: "Pending \(pending.image.target.rawValue) activation requires reconcile.", requiresReconciliation: true)
                commit(pendingState)
            }
            return current
        } catch { fail(error, unresolved: false); throw error }
    }

    public func install(target: DeviceFirmwareTarget, imageURL: URL, manifestURL: URL? = nil, workflowID: UUID? = nil) async throws -> DeviceFirmwareUpdateSnapshot {
        try Task.checkCancellation()
        try reserve(target)
        defer { busy = false }
        do {
            try validatePaths(imageURL: imageURL, manifestURL: manifestURL)
            guard try await journal.load() == nil else { throw DeviceFirmwareUpdateError.unresolvedActivation }
            if target == .p4 {
                let image = try screenInspector.inspectImage(at: imageURL, manifestURL: manifestURL)
                var value = current
                value.image = Self.deviceFirmwareImageMetadata(from: image.metadata)
                commit(value)
                let operationID = current.operationID
                let stream = await screen.makeSnapshotStream()
                let progress = Task { [weak self] in
                    for await snapshot in stream {
                        guard !Task.isCancelled else { break }
                        await self?.forwardScreen(snapshot, operationID: operationID)
                    }
                }
                defer { progress.cancel() }
                let result = try await screen.installAndActivate(image: image, workflowID: workflowID)
                value = current
                value.screen = await screen.snapshot()
                value.inspection = .init(observation: result.confirmation.observation, deviceIdentity: nil, endpointStatus: nil)
                value.phase = .succeeded
                value.failure = nil
                commit(value)
            } else {
                let artifact = try micInspector.inspect(target: target, imageURL: imageURL, manifestURL: manifestURL)
                try await screen.withPeripheralMaintenance(workflowID: workflowID) { [self] in try await installMic(artifact) }
            }
            return current
        } catch {
            let unresolved: Bool
            do { unresolved = try await journal.load() != nil }
            catch { unresolved = true }
            let p4 = target == .p4 ? await screen.snapshot() : nil
            // The inner transfer may also have failed to query/abort recovery.
            // Preserve that evidence while upgrading the durable-journal blocking state.
            fail(error, unresolved: unresolved || p4?.failure?.requiresReconciliation == true,
                 description: current.failure?.description)
            throw error
        }
    }

    public func reconcile(target: DeviceFirmwareTarget) async throws -> DeviceFirmwareUpdateSnapshot {
        try reserve(target)
        defer { busy = false }
        do {
            if target == .p4 {
                let confirmation = try await screen.reconcileCurrentDevice()
                var value = current
                value.screen = await screen.snapshot()
                value.inspection = .init(observation: confirmation.observation, deviceIdentity: nil, endpointStatus: nil)
                value.phase = .succeeded
                commit(value)
            } else {
                try await screen.withPeripheralMaintenance { [self] in
                    try await reconcileMic(target: target)
                }
            }
            return current
        } catch {
            let unresolved: Bool
            if target == .p4 {
                // An activation error with an undecided conclusion leaves no blocked marker in the screen snapshot, so it must be judged undecided by the error itself.
                let pendingByError = (error as? ScreenFirmwareActivationError)?.outcomeStillPending == true
                let pendingBySnapshot = await screen.snapshot().failure?.requiresReconciliation == true
                unresolved = pendingByError || pendingBySnapshot
            } else {
                do { unresolved = try await journal.load() != nil }
                catch { unresolved = true }
            }
            fail(error, unresolved: unresolved)
            throw error
        }
    }

    private func reconcileMic(target: DeviceFirmwareTarget) async throws {
        guard let record = try await journal.load(), record.image.target == target else {
            throw DeviceFirmwareUpdateError.invalidRequest("No pending activation for this target.")
        }
        commit(.init(target: target, phase: .confirming, operationID: record.operationID, image: record.image))
        let session = try await provider.acquire(target: target)
        do {
            try await verify(session, record: record, requiresRecordedScreen: true)
            await session.release()
        } catch { await session.release(); throw error }
    }

    private func installMic(_ image: MicFirmwareArtifact) async throws {
        // TX is written via the P4's USB Host and must be present first; RX goes over the P4 UART and does not depend on whether the controller is plugged in.
        if image.metadata.target == .tx {
            guard try await controller.checkControllerUSB().isReady else { throw ControllerUSBCheckError.notConnected }
        }
        let session = try await provider.acquire(target: image.metadata.target)
        var endIntent = false
        var beginAttempted = false
        do {
            // Whether the version should be flashed is decided by the workflow; here we only confirm the receiver is idle and not in the middle of a previous OTA.
            let before = try await session.query()
            guard before.isRunning else {
                throw DeviceFirmwareUpdateError.invalidRequest(
                    "\(image.metadata.target.rawValue.uppercased()) is not idle (state=\(before.state), detail=\(before.detail)).")
            }
            var value = current
            value.image = image.metadata
            value.progress = .init(completedByteCount: 0, totalByteCount: image.contents.count)
            commit(value)
            beginAttempted = true
            let begin = try await session.begin(image: image)
            try require(begin, state: 2, offset: 0)
            var offset = 0
            while offset < image.contents.count {
                let end = min(offset + 192, image.contents.count)
                let observation = try await session.writeChunk(offset: offset, data: image.contents.subdata(in: offset..<end))
                try require(observation, state: 3, offset: end)
                offset = end
                value = current
                value.phase = .transferring
                value.progress = .init(completedByteCount: offset, totalByteCount: image.contents.count)
                value.observation = observation
                commit(value)
            }
            // Read while the session holds the connection the image went to. The controller behind it has no identity.
            let screenIdentity = image.metadata.target == .rx ? await pendingCheck.screenIdentity() : nil
            let record = MicFirmwareActivationRecord(operationID: current.operationID!, image: image.metadata,
                                                     screenIdentity: screenIdentity)
            // Any ambiguous journal write leaves the record in place and sends no END.
            try await journal.reserve(record)
            endIntent = true
            value = current
            value.phase = .confirming
            commit(value)
            do { _ = try await session.end() }
            catch let error as MicFirmwareTransportError {
                switch error {
                case .timeout, .unavailable, .deviceRejected: break // END may have committed; observe, never replay.
                default: throw error
                }
            }
            try await verify(session, record: record)
            await session.release()
        } catch {
            var failure = error.localizedDescription
            if beginAttempted && !endIntent {
                // Only an observed pre-commit receiver state permits a single ABORT.
                do {
                    let observation = try await session.query()
                    if [1, 2, 3].contains(observation.state) { _ = try await session.abort() }
                } catch { failure += " Recovery query/abort failed: \(error.localizedDescription)" }
            }
            await session.release()
            fail(error, unresolved: endIntent, description: failure)
            throw error
        }
    }

    private func verify(_ session: any MicFirmwareSession, record: MicFirmwareActivationRecord,
                        requiresRecordedScreen: Bool = false) async throws {
        let deadline = ContinuousClock.now.advanced(by: confirmationTimeout(record.image.target))
        var stability = MicFirmwareRevisionStability(duration: stableDuration)
        while ContinuousClock.now < deadline {
            do {
                let observation = try await session.query()
                if requiresRecordedScreen { try await pendingCheck.requireRecordedScreen(record) }
                if observation.state >= 0x80 || observation.detail != 0 {
                    throw MicFirmwareTransportError.deviceRejected("state=\(observation.state), detail=\(observation.detail)")
                }
                var value = current
                value.observation = observation
                commit(value)
                if let revision = stability.settledRevision(after: observation), revision == record.image.revision {
                    try await resolve(record)
                    value.phase = .succeeded
                    value.failure = nil
                    commit(value)
                    return
                }
            } catch let error as MicFirmwareTransportError {
                switch error {
                case .timeout, .unavailable, .deviceRejected:
                    // Match the proven sender: QUERY can be rejected while the peripheral
                    // reboots. Only stable idle + target revision can resolve the journal.
                    stability.settledRevision(after: nil)
                default: throw error
                }
            }
            try await Task.sleep(for: confirmationPollInterval)
        }
        throw DeviceFirmwareUpdateError.installationUnverified
    }

    /// A record that cannot be cleared leaves the result unconfirmed, whatever the device showed.
    private func resolve(_ record: MicFirmwareActivationRecord) async throws {
        do { try await journal.resolve(operationID: record.operationID) }
        catch {
            log("Could not clear the pending \(record.image.target.rawValue.uppercased()) firmware record "
                + "\(record.operationID.uuidString); the result stays unconfirmed: \(String(reflecting: error))", .error)
            fail(error, unresolved: true)
            throw error
        }
    }

    private func require(_ value: MicFirmwareObservation, state: UInt8, offset: Int) throws {
        guard value.state == state, value.detail == 0, value.nextOffset == offset, value.maximumChunkSize == 192 else {
            throw MicFirmwareTransportError.unexpectedResponse("expected state \(state), next \(offset); got \(value)")
        }
    }

    private func reserve(_ target: DeviceFirmwareTarget) throws {
        guard !busy else { throw DeviceFirmwareUpdateError.busy }
        busy = true
        commit(.init(target: target, phase: .preparing, operationID: UUID()))
    }

    private func validatePaths(imageURL: URL, manifestURL: URL?) throws {
        guard imageURL.isFileURL, imageURL.path.hasPrefix("/"),
              manifestURL.map({ $0.isFileURL && $0.path.hasPrefix("/") }) ?? true else {
            throw DeviceFirmwareUpdateError.invalidRequest("Use absolute image and manifest paths.")
        }
    }

    /// An unconfirmed TX/RX result stays unconfirmed after a later error. The Screen's failure here is a copy that may trail it.
    private func fail(_ error: any Error, unresolved: Bool, description: String? = nil) {
        var value = current
        let unresolved = unresolved || (value.target != .p4 && value.failure?.requiresReconciliation == true)
        value.phase = unresolved ? .outcomeUnknown : .failed
        value.failure = .init(description: description ?? error.localizedDescription,
                               requiresReconciliation: unresolved,
                               diagnostic: String(reflecting: error))
        commit(value)
    }

    private func commit(_ value: DeviceFirmwareUpdateSnapshot) {
        guard current != value else { return }
        current = value
        snapshots.yield(value)
    }

    private func forwardScreen(_ snapshot: ScreenFirmwareUpdateSnapshot, operationID: UUID?) {
        guard busy, current.operationID == operationID, current.target == .p4,
              current.phase != .succeeded else { return }
        var value = current
        applyScreen(snapshot, to: &value)
        commit(value)
    }

    private func applyScreen(_ snapshot: ScreenFirmwareUpdateSnapshot, to value: inout DeviceFirmwareUpdateSnapshot) {
        value.screen = snapshot
        value.progress = snapshot.progress
        value.failure = snapshot.failure
        switch snapshot.phase {
        case .idle:
            if value.phase != .succeeded && !busy { value.phase = .idle }
        case .preparing: value.phase = .preparing
        case .transferring: value.phase = .transferring
        case .awaitingReconciliation: value.phase = .confirming
        case .outcomeUnknown: value.phase = .outcomeUnknown
        case .failed: value.phase = .failed
        }
    }

    private static func deviceFirmwareImageMetadata(from image: ScreenFirmwareImageMetadata) -> DeviceFirmwareImageMetadata {
        .init(target: .p4, productID: image.projectName, version: image.version,
              byteCount: image.byteCount, sha256: image.sha256)
    }
}
