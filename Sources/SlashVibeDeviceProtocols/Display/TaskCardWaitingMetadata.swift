/// Question position is one-based. It cannot be inferred from the opaque waiting ID.
public struct TaskCardWaitingMetadata: Sendable, Equatable, Codable {
    public let index: UInt16
    public let total: UInt16
    public let canSkip: Bool
    public let canOpen: Bool
    public let completingOnMac: Bool

    public init(index: UInt16, total: UInt16, canSkip: Bool, canOpen: Bool, completingOnMac: Bool) {
        precondition(index > 0 && index <= total)
        self.index = index
        self.total = total
        self.canSkip = canSkip
        self.canOpen = canOpen
        self.completingOnMac = completingOnMac
    }
}
