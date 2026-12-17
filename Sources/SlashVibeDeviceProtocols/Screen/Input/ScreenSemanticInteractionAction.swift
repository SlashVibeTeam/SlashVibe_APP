import Foundation

public enum ScreenSemanticInteractionActionKind: Sendable, Equatable, Codable {
    case submitWaitingOption
    case openHostSession
    case returnHostSession
    case previousQuestion
    case skipQuestion

    /// Returning control has no result packet. All other actions echo their original kind.
    public var resultKind: USBUserAction.Kind? {
        switch self {
        case .submitWaitingOption: .submitWaitingOption
        case .previousQuestion: .previousQuestion
        case .skipQuestion: .skipQuestion
        case .openHostSession: .openHostSession
        case .returnHostSession: nil
        }
    }
}

public struct ScreenSemanticInteractionAction: Sendable, Equatable, Codable {
    public let kind: ScreenSemanticInteractionActionKind
    public let optionKind: TaskCardInteractionOptionKind
    public let taskID: UInt64
    public let snapshotSequence: UInt64
    public let waitingID: UInt64
    public let optionID: UInt64
    /// The checked bitmap submitted by the device, with bit 0–5 corresponding to the delivery order of the current options; older mirrors may send `optionID` instead.
    public let choices: UInt8?
    /// The dictation round carried when Other is selected on submit.
    public let dictationRound: UInt32?
    /// The operation number the device gave this user action, by which the host returns the operation result. An unnumbered action uses 0 and requires no reply.
    public let operationNumber: UInt32

    public init(
        kind: ScreenSemanticInteractionActionKind,
        optionKind: TaskCardInteractionOptionKind = .normal,
        taskID: UInt64,
        snapshotSequence: UInt64,
        waitingID: UInt64 = 0,
        optionID: UInt64 = 0,
        choices: UInt8? = nil,
        dictationRound: UInt32? = nil,
        operationNumber: UInt32 = 0
    ) {
        precondition(taskID != 0)
        precondition(snapshotSequence != 0)
        precondition(kind == .submitWaitingOption || dictationRound == nil)
        switch kind {
        case .submitWaitingOption:
            precondition(waitingID != 0)
            // Choose either the device's bitmap or the simulated screen's stable ID.
            precondition((optionID != 0) != (choices != nil))
        case .previousQuestion, .skipQuestion:
            precondition(optionKind == .normal)
            precondition(waitingID != 0)
            precondition(optionID == 0 && choices == nil)
        case .openHostSession:
            // The question number is carried when opening the Mac input box for a specific question; it is 0 when opening an ordinary detail.
            precondition(optionKind == .normal)
            precondition(optionID == 0)
            precondition(choices == nil)
        case .returnHostSession:
            precondition(optionKind == .normal)
            precondition(waitingID == 0)
            precondition(optionID == 0)
            precondition(choices == nil)
        }
        self.kind = kind
        self.optionKind = optionKind
        self.taskID = taskID
        self.snapshotSequence = snapshotSequence
        self.waitingID = waitingID
        self.optionID = optionID
        self.choices = choices
        self.dictationRound = dictationRound
        self.operationNumber = operationNumber
    }
}
