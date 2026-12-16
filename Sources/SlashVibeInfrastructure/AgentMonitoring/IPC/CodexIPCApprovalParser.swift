import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

enum CodexIPCApprovalParser {
    static func requestID(from raw: Any?) -> CodexIPCRequestID? {
        if let number = raw as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(),
           abs(number.doubleValue) <= 9_007_199_254_740_991,
           number.doubleValue.rounded() == number.doubleValue {
            return .int(number.intValue)
        }
        if let string = nonEmpty(raw) {
            return .string(string)
        }
        return nil
    }

    static func parse(
        _ frame: [String: Any], conversationID: String, epoch: String
    ) -> CodexIPCPendingApproval? {
        guard let id = requestID(from: frame["id"]),
              let name = frame["method"] as? String,
              let method = CodexIPCApprovalRoute.Method(rawValue: name),
              let params = frame["params"] as? [String: Any],
              params["threadId"] as? String == conversationID,
              let turn = nonEmpty(params["turnId"]),
              let item = nonEmpty(params["itemId"])
        else { return nil }

        let operation: AgentOperation
        switch method {
        case .command:
            if let context = params["networkApprovalContext"] as? [String: Any] {
                guard let host = HookText.sanitized(nonEmpty(context["host"])),
                      let scheme = HookText.sanitized(nonEmpty(context["protocol"])) else { return nil }
                operation = .tool(name: "network-access", inputSummary: "\(scheme)://\(host)")
            } else if let command = HookText.sanitized(nonEmpty(params["command"]), max: 32_000) {
                operation = .shell(command: command)
            } else { return nil }
        case .file:
            operation = .tool(name: "apply_patch", inputSummary: HookText.sanitized(nonEmpty(params["grantRoot"])))
        }

        let decisions = params["availableDecisions"] as? [Any]
        let simpleDecisions = decisions?.compactMap { $0 as? String }
        // Writing back the two options requires availableDecisions to offer both accept and a deny equivalent.
        // Policy amendments widen authorization and cannot be represented by the two buttons.
        let canRespond = decisions == nil
            || (simpleDecisions?.contains("accept") == true
                && (simpleDecisions?.contains("decline") == true
                    || simpleDecisions?.contains("cancel") == true))
        return CodexIPCPendingApproval(
            route: CodexIPCApprovalRoute(
                conversationID: conversationID, requestID: id,
                method: method, epoch: epoch
            ),
            turnKey: turn,
            toolActivityKey: item,
            prompt: ApprovalPrompt(operation: operation, reason: HookText.sanitized(nonEmpty(params["reason"]))),
            responseCapability: canRespond ? .writeBack : .sourceOnly
        )
    }

    private static func nonEmpty(_ raw: Any?) -> String? {
        guard let value = raw as? String, !value.isEmpty else { return nil }
        return value
    }
}
