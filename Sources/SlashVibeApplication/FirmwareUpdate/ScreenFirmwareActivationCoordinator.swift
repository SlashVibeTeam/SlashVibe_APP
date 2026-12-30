import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

public actor ScreenFirmwareActivationCoordinator {
    private let journal: any ScreenFirmwareActivationJournalStore
    private let endSender: any ScreenFirmwareActivationEndPort
    private let currentScreenEndpoint: @Sendable () async -> DeviceEndpointSnapshot?
    private let physicalScreenState: @Sendable () async -> ScreenConnectionState?
    private let now: @Sendable () -> Date
    private let makeOperationID: @Sendable () -> UUID

    private var activationInProgress = false
    private var reconciliationInProgress = false

    public init(
        journal: any ScreenFirmwareActivationJournalStore,
        endSender: any ScreenFirmwareActivationEndPort,
        currentScreenEndpoint: @escaping @Sendable () async -> DeviceEndpointSnapshot? = { nil },
        physicalScreenState: @escaping @Sendable () async -> ScreenConnectionState? = { nil },
        now: @escaping @Sendable () -> Date = Date.init,
        makeOperationID: @escaping @Sendable () -> UUID = UUID.init
    ) {
        self.journal = journal
        self.endSender = endSender
        self.currentScreenEndpoint = currentScreenEndpoint
        self.physicalScreenState = physicalScreenState
        self.now = now
        self.makeOperationID = makeOperationID
    }

    public func status() async -> ScreenFirmwareActivationStatus {
        do {
            if let record = try await journal.load() {
                return .outcomeUnknown(record)
            }
            return .clear
        } catch {
            return .journalUnreadable(error.localizedDescription)
        }
    }

    /// Ends the record with its result unknown.
    public func archiveFailedUpdate() async throws {
        guard !activationInProgress, !reconciliationInProgress else {
            throw ScreenFirmwareActivationError.activationAlreadyInProgress
        }
        reconciliationInProgress = true
        defer { reconciliationInProgress = false }
        try await journal.archiveFailedUpdate()
    }

    @discardableResult
    public func sendActivationEndOnce(
        image: ScreenFirmwareImageMetadata,
        targetPartition: String
    ) async throws -> ScreenFirmwareActivationRecord {
        guard !activationInProgress, !reconciliationInProgress else {
            throw ScreenFirmwareActivationError.activationAlreadyInProgress
        }
        activationInProgress = true
        defer { activationInProgress = false }

        // Read while the update session holds the connection the image went to. The registry would show the simulated device
        // when that one holds the endpoint meanwhile.
        let screenIdentity = await physicalScreenState()?.deviceInstanceIdentity
        let record = ScreenFirmwareActivationRecord(
            operationID: makeOperationID(),
            imageSHA256: image.sha256,
            imageProjectName: image.projectName,
            imageVersion: image.version,
            imageByteCount: image.byteCount,
            targetPartition: targetPartition,
            createdAt: now(),
            imageELFSHA256: image.elfSHA256,
            screenIdentity: screenIdentity
        )

        do {
            // This is a write-ahead barrier: once persisted, END must never be replayed.
            switch try await journal.reserve(record) {
            case .reserved: break
            case .existing(let existing):
                throw ScreenFirmwareActivationError.pendingActivationRequiresReconciliation(existing.operationID)
            }
        } catch let error as ScreenFirmwareActivationError {
            throw error
        } catch {
            throw ScreenFirmwareActivationError.activationJournalUnreadable(
                error.localizedDescription
            )
        }

        do {
            try await endSender.sendActivationEnd()
            return record
        } catch {
            throw ScreenFirmwareActivationError.activationOutcomeUnknown(
                "The Screen did not confirm the firmware commit (operation \(record.operationID.uuidString)); the result is checked automatically on the next connection."
            )
        }
    }

    public func reconcile(
        observation: ScreenFirmwareDeviceObservation
    ) async throws -> ScreenFirmwareActivationConfirmation {
        guard !activationInProgress, !reconciliationInProgress else {
            throw ScreenFirmwareActivationError.activationAlreadyInProgress
        }
        reconciliationInProgress = true
        defer { reconciliationInProgress = false }

        let record: ScreenFirmwareActivationRecord
        do {
            guard let loaded = try await journal.load() else {
                throw ScreenFirmwareActivationError.noPendingActivation
            }
            record = loaded
        } catch let error as ScreenFirmwareActivationError {
            throw error
        } catch {
            throw ScreenFirmwareActivationError.activationJournalUnreadable(
                error.localizedDescription
            )
        }

        switch try await verdict(on: record, observation: observation) {
        case .installed:
            try await resolveJournal(record: record)
            return ScreenFirmwareActivationConfirmation(
                operationID: record.operationID,
                observation: observation
            )
        case .awaitingRestart:
            throw ScreenFirmwareActivationError.activationAwaitingRestart(
                targetPartition: record.targetPartition
            )
        case .rolledBack(let targetPartition):
            try await resolveJournal(record: record)
            throw ScreenFirmwareActivationError.activationRolledBack(
                targetPartition: targetPartition
            )
        case .notApplied(let targetPartition, let reasons):
            try await resolveJournal(record: record)
            throw ScreenFirmwareActivationError.activationNotApplied(
                targetPartition: targetPartition,
                reasons: reasons
            )
        case .inconclusive(let reasons):
            throw ScreenFirmwareActivationError.reconciliationInconclusive(reasons)
        }
    }

    /// The only way a device read becomes a verdict on a record, for concluding it and for restarting the Screen alike.
    /// Throws when the read is not of the current connection, or the Screen on that connection is not the one the record names.
    func verdict(
        on record: ScreenFirmwareActivationRecord,
        observation: ScreenFirmwareDeviceObservation
    ) async throws -> ScreenFirmwareActivationVerdict {
        let screen = try await currentEndpoint(of: observation)
        if let error = DeviceFirmwareUpdateError.unattributable(
            recorded: record.screenIdentity, attached: screen.descriptor.deviceInstanceIdentity) { throw error }
        return ScreenFirmwareActivationVerifier.verdict(record: record, observation: observation)
    }

    private func resolveJournal(record: ScreenFirmwareActivationRecord) async throws {
        do {
            guard try await journal.resolve(operationID: record.operationID) else {
                throw ScreenFirmwareActivationError.activationOutcomeUnknown(
                    "Activation journal \(record.operationID.uuidString) was superseded before reconciliation completed."
                )
            }
        } catch let error as ScreenFirmwareActivationError {
            throw error
        } catch {
            throw ScreenFirmwareActivationError.activationOutcomeUnknown(
                "Device state was verified, but journal \(record.operationID.uuidString) could not be cleared."
            )
        }
    }

    private func currentEndpoint(
        of observation: ScreenFirmwareDeviceObservation
    ) async throws -> DeviceEndpointSnapshot {
        let endpoint = await currentScreenEndpoint()
        let endpointStatusAccepted = endpoint?.status == .ready
            || (endpoint?.status == .degraded && observation.isLegacyFactory)
        guard let endpoint, endpoint.descriptor.role == .screen,
              endpointStatusAccepted,
              endpoint.bindingGeneration == observation.bindingGeneration else {
            throw ScreenFirmwareActivationError.deviceObservationNotCurrent(
                expected: endpoint?.bindingGeneration,
                received: observation.bindingGeneration
            )
        }
        return endpoint
    }
}
