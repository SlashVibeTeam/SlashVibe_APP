import Foundation

/// Written before END; retained until the device the image went into is observed stable on a revision, the target one or
/// another, or the user ends the task. Where that device cannot be told apart (TX, or no `screenIdentity`), only the
/// user ends it, short of an explicit reconcile. The installing run itself resolves it only on the target revision.
public struct MicFirmwareActivationRecord: Codable, Sendable, Equatable {
    public let operationID: UUID
    public let image: DeviceFirmwareImageMetadata
    public let createdAt: Date
    /// The Screen the image went through; the receiver is inside it, so it stands for the receiver too. Nil for TX, whose
    /// controller reports no identity, and when none was read.
    public let screenIdentity: DeviceInstanceIdentity?

    public init(operationID: UUID, image: DeviceFirmwareImageMetadata, createdAt: Date = Date(),
                screenIdentity: DeviceInstanceIdentity? = nil) {
        self.operationID = operationID
        self.image = image
        self.createdAt = createdAt
        self.screenIdentity = screenIdentity
    }
}

public protocol MicFirmwareActivationJournalStore: Sendable {
    func load() async throws -> MicFirmwareActivationRecord?
    func reserve(_ record: MicFirmwareActivationRecord) async throws
    func resolve(operationID: UUID) async throws
    func archiveFailedUpdate() async throws
}

public extension MicFirmwareActivationJournalStore {
    func archiveFailedUpdate() async throws {
        throw MicFirmwareJournalError.writeFailed("Activation archive is not supported.")
    }
}

public enum MicFirmwareJournalError: Error, Sendable, Equatable, LocalizedError {
    case unreadable(String)
    case writeFailed(String)
    case pendingActivation
    case identityMismatch

    public var errorDescription: String? {
        switch self {
        case .unreadable(let reason): "Microphone activation journal is unreadable: \(reason)"
        case .writeFailed(let reason): "Cannot persist microphone activation: \(reason)"
        case .pendingActivation: "A microphone activation is pending reconciliation."
        case .identityMismatch: "The microphone activation record changed."
        }
    }
}
