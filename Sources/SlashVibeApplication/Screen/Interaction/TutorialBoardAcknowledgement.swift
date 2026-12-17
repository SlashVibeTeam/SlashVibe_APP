/// Whether the device shows the practice board the tutorial asked for. Two number spaces meet here: the coordinator
/// sequences its publications, and the device reports the snapshot number of the publication it displays. That number
/// is the USB transaction number, which falls behind the sequence once a publication was coalesced or changed nothing.
struct TutorialBoardAcknowledgement {
    /// The first publication sequence that can carry the current board.
    private(set) var minimumSequence: UInt64 = 0
    /// The sequence of the applied publication that carries the current board; nil until one is applied.
    private(set) var appliedSequence: UInt64?
    /// The device's snapshot number of the first applied publication that carried the current board.
    private(set) var minimumSnapshotNumber: UInt64?

    var isAcknowledged: Bool { appliedSequence != nil }

    /// The board changed: only a publication built from now on can show it.
    mutating func boardChanged(afterSequence sequence: UInt64) {
        minimumSequence = sequence + 1
        appliedSequence = nil
        minimumSnapshotNumber = nil
    }

    /// The connection changed: the device holds nothing until a publication is applied again.
    mutating func connectionChanged() {
        appliedSequence = nil
        minimumSnapshotNumber = nil
    }

    /// Records an applied publication and returns whether it carries the current board. Content dedup produces no new
    /// frame and no new acknowledgement, so a publication that changed nothing is never recorded.
    @discardableResult
    mutating func applied(sequence: UInt64, snapshotNumber: UInt64, showsBoard: Bool) -> Bool {
        guard showsBoard, sequence >= minimumSequence else { return false }
        if appliedSequence == nil { minimumSnapshotNumber = snapshotNumber }
        appliedSequence = sequence
        return true
    }

    /// Whether a device-reported snapshot number belongs to a publication that showed the current board.
    func showsCurrentBoard(snapshotNumber: UInt64) -> Bool {
        guard let minimumSnapshotNumber else { return false }
        return snapshotNumber >= minimumSnapshotNumber
    }
}
