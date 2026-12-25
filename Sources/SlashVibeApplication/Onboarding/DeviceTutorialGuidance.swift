extension DeviceTutorialCoordinator {
    /// Only a detail page can be off the path: its task is reported, a list row is not.
    public nonisolated static func isOffPath(
        step: Step,
        pageName: String,
        lastListFocus: Int
    ) -> Bool {
        guard pageName.lowercased().contains("detail") else { return false }
        switch step {
        case .select:
            return true
        case .detail, .scroll, .openConversation, .voice:
            return lastListFocus != 1
        case .request:
            return lastListFocus != 0
        default:
            return false
        }
    }

    /// `scroll` on a list stands for finding the session: move up or down to it, then right to open it.
    public nonisolated static func guidanceMotion(
        step: Step,
        pageName: String,
        lastListFocus: Int,
        voiceButton: Int = 1,
        recovering: Bool = false
    ) -> String? {
        let detail = pageName.lowercased().contains("detail")
        if recovering { return "left" }
        switch step {
        case .select:
            return detail ? "left" : "scroll"
        case .detail, .scroll:
            return "scroll"
        case .openConversation:
            return detail ? "right" : "scroll"
        case .voice:
            return "button\(min(max(voiceButton, 1), 3))"
        case .request:
            if detail { return lastListFocus == 0 ? "button2" : "left" }
            return "scroll"
        case .result:
            return "button2"
        case .scenarios:
            return "right"
        default:
            return nil
        }
    }
}
