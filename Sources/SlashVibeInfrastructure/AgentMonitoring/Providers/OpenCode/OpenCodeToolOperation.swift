import Foundation
import SlashVibeDomain

/// OpenCode tool input → `AgentOperation`: shell takes `command`, other tools take one main input field as the summary.
enum OpenCodeToolOperation {
    static let shellToolName = "shell"

    static func operation(toolName: String, input: HookJSON?) -> AgentOperation? {
        if toolName == shellToolName {
            guard let command = OpenCodeObservationAdapter.sanitized(input?.value(forKey: "command")?.string) else {
                return nil
            }
            return .shell(command: command)
        }
        return .tool(name: toolName, inputSummary: summarize(input))
    }

    private static func summarize(_ input: HookJSON?) -> String? {
        guard let object = input?.object else { return nil }
        for key in ["filePath", "path", "command", "pattern", "url", "description", "query", "prompt"] {
            if let value = OpenCodeObservationAdapter.sanitized(object[key]?.string) {
                return value
            }
        }
        return nil
    }
}
