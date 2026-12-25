import Foundation

/// A request the Agent is currently waiting on the user to handle.
public enum UserInputRequest: Sendable, Equatable {
    case approval(ApprovalRequest)
    case question(QuestionRequest)
    case planApproval(PlanApprovalRequest)
    case userAction(UserActionRequest)

    public var id: UserInputID {
        switch self {
        case .approval(let request):
            return request.id
        case .question(let request):
            return request.id
        case .planApproval(let request):
            return request.id
        case .userAction(let request):
            return request.id
        }
    }

    public var kind: UserInputKind {
        switch self {
        case .approval:
            return .approval
        case .question:
            return .question
        case .planApproval:
            return .planApproval
        case .userAction:
            return .userAction
        }
    }

    /// The `activityKey` of the same-turn tool whose end closes this request: the tool waits for the answer, so a finished
    /// tool means nobody does. Nil when only the request's own source can close it — an approval with `.source` authority,
    /// a message-anchored question or plan (the Agent does not wait inside a tool), and a userAction.
    public var gatingToolActivityKey: String? {
        switch self {
        case .approval(let request):
            return request.resolutionAuthority == .toolOrSource ? request.toolActivityKey : nil
        case .question(let request):
            guard case .toolActivity(let key) = request.anchor else { return nil }
            return key
        case .planApproval(let request):
            guard case .toolActivity(let key, _) = request.anchor else { return nil }
            return key
        case .userAction:
            return nil
        }
    }

    public var requestedAt: Date {
        switch self {
        case .approval(let request):
            return request.requestedAt
        case .question(let request):
            return request.requestedAt
        case .planApproval(let request):
            return request.requestedAt
        case .userAction(let request):
            return request.requestedAt
        }
    }
}
