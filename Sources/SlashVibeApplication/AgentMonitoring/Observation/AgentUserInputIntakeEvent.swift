import SlashVibeDomain

/// Diagnostic record of one report of a user input request reaching the reduction: where it came from, the capability it carried,
/// what the reduction did with it, and, for a question the reduction kept, whether the Screen can answer it.
///
/// The Application layer does not depend on logging facilities; Composition consumes `AgentMonitorCoordinator.intakeEvents`
/// into the persisted agent log. A waiting card that never shows on the device is traced from this line: a request that
/// never reached the reduction has no line, a dropped one names the reduction's reason, and a kept one names why the Screen
/// hands it to the Mac. The record carries shapes and identities only, never question or option text.
public struct AgentUserInputIntakeEvent: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// A live event: a hook frame or an agent connection.
        case direct
        /// A persisted record, such as a transcript line.
        case record
    }

    public let sessionID: SessionID
    public let turnKey: String
    public let requestKey: String
    public let kind: UserInputKind
    public let source: Source
    /// The capability the observation carried.
    public let requestedCapability: UserInputResponseCapability
    public let disposition: AgentObservationDisposition
    /// The question the reduction holds after this observation; nil for other kinds, for a request it did not keep and for
    /// one already answered.
    public let question: QuestionState?

    public struct QuestionState: Sendable, Equatable {
        /// The capability after merging every source.
        public let capability: UserInputResponseCapability
        /// One entry per question: its answer mode and option count, such as `multi4`.
        public let shape: [String]
        /// Why the Screen hands the request to the Mac; nil when the Screen can answer it. It judges the question alone: a
        /// plan, approval, user action or earlier question the card shows first is not considered.
        public let screenHandoffReason: String?
    }

    /// The event for `observation`, or nil when it is not a user input request.
    init?(
        observation: AgentObservation,
        disposition: AgentObservationDisposition,
        registry: AgentPresenceIndex
    ) {
        guard case .activity(let turnKey, .userInput(let input)) = observation.payload,
              case .requested(let request) = input.update else { return nil }
        self.sessionID = observation.sessionID
        self.turnKey = turnKey
        self.requestKey = input.requestKey
        self.kind = input.kind
        self.source = observation.evidence == .directEvent ? .direct : .record
        self.requestedCapability = request.responseCapability
        self.disposition = disposition
        let turnID = TurnID(sessionID: observation.sessionID, turnKey: turnKey)
        self.question = (registry.allPresences[observation.sessionID]?.turns[turnID]?.inputInbox).flatMap { inbox in
            inbox.pendingQuestions.first { $0.id.requestKey == input.requestKey }.map { question in
                QuestionState(
                    capability: question.responseCapability,
                    shape: question.prompt.questions.map(Self.shape),
                    screenHandoffReason: AgentTaskBoardProjection.screenHandoffReason(for: question, inbox: inbox)
                )
            }
        }
    }

    private static func shape(_ question: QuestionItem) -> String {
        switch question.answerMode {
        case .freeText: "free"
        case .singleChoice(let options): "single\(options.count)"
        case .multipleChoice(let options): "multi\(options.count)"
        }
    }
}

extension UserInputRequestObservation {
    var responseCapability: UserInputResponseCapability {
        switch self {
        case .approval(let request): request.responseCapability
        case .question(let request): request.responseCapability
        case .planApproval(let request): request.responseCapability
        case .userAction(let request): request.responseCapability
        }
    }
}

extension AgentObservation {
    var requestedWriteBackID: UserInputID? {
        guard case .activity(let key, .userInput(let input)) = payload,
              case .requested(let request) = input.update, request.responseCapability == .writeBack else { return nil }
        return UserInputID(turnID: TurnID(sessionID: sessionID, turnKey: key),
                           kind: input.kind, requestKey: input.requestKey)
    }
}
