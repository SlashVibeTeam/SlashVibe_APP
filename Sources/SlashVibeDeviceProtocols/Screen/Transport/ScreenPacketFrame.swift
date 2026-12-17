import Foundation

public enum ScreenPacketKind: String, Sendable, Equatable, Codable {
    case hello
    case displaySnapshotFrame
    case ping
    case requestDeviceStatus
    case setDisplayBrightness
    case goodbye
}

public struct ScreenPacketFrame: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public var kind: ScreenPacketKind
    public var sequence: UInt64
    public var chunkIndex: Int
    public var chunkCount: Int
    public var payload: Data
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: ScreenPacketKind,
        sequence: UInt64,
        chunkIndex: Int = 0,
        chunkCount: Int = 1,
        payload: Data,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.sequence = sequence
        self.chunkIndex = chunkIndex
        self.chunkCount = chunkCount
        self.payload = payload
        self.createdAt = createdAt
    }
}
