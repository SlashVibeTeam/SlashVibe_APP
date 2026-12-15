import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Owns one inline Other dictation round and orders its confirmation and terminal result.
@MainActor
final class ScreenOtherDictationCoordinator {
    /// Read again when transcription finishes because the displayed question can change during capture.
    struct Context {
        let snapshot: AgentMonitorSnapshot
        let bindings: PublishedInteractionBindings
    }

    private let transport: any ScreenOtherDictationResultPort
    private let questionWorkflow: ScreenQuestionWorkflow
    private let hostSessionHandoff: HostSessionHandoffCoordinator
    private let logHandler: @Sendable (String, LogLevel) -> Void
    /// Dictation inside the Screen's Other row; with no voice port, pressing a candidate produces no round.
    private let voicePort: (any DisplayOtherDictationPort)?
    /// The in-progress Other round: candidate, task, and the write task for the round-open confirmation (the terminal state waits for it to finish writing).
    private struct ScreenOtherRound {
        let candidate: USBInputReport.OtherCandidate
        let taskID: UInt64
        let generation: EndpointBindingGeneration
        var startSend: Task<Void, Never>?
    }
    private var screenOtherRound: ScreenOtherRound?

    init(
        voicePort: (any DisplayOtherDictationPort)?,
        transport: any ScreenOtherDictationResultPort,
        questionWorkflow: ScreenQuestionWorkflow,
        hostSessionHandoff: HostSessionHandoffCoordinator,
        logHandler: @escaping @Sendable (String, LogLevel) -> Void
    ) {
        self.voicePort = voicePort
        self.transport = transport
        self.questionWorkflow = questionWorkflow
        self.hostSessionHandoff = hostSessionHandoff
        self.logHandler = logHandler
    }

    func reset() {
        screenOtherRound = nil
    }

    /// The device presses KEY1 on the Other row: the candidate must land on a currently published answerable question, and a round is then opened with `.screenOther`.
    /// The round-open confirmation writes `0x29` state 2 first; the terminal state waits for it to finish before being written, and on failure the original draft on the device is kept.
    /// Returns false for another press during an active Other round so the caller can stop the
    /// existing capture. A rejected candidate is consumed to prevent a generic paste.
    func begin(
        _ candidate: USBInputReport.OtherCandidate,
        generation: EndpointBindingGeneration?,
        current: @escaping @MainActor () -> Context?
    ) -> Bool {
        guard screenOtherRound == nil else { return false }
        guard let port = voicePort, let generation, let context = current(),
              let taskID = screenOtherTaskID(for: candidate, in: context) else {
            logHandler("rejected Screen Other candidate: not on the current published question", .warning)
            return true
        }
        screenOtherRound = ScreenOtherRound(
            candidate: candidate, taskID: taskID, generation: generation)
        do {
            let start = try port.beginScreenOtherDictation { [weak self] completion in
                self?.finishScreenOtherDictation(candidate, completion: completion, current: current)
            }
            switch start {
            case .started:
                sendScreenOtherResult(
                    candidate, taskID: taskID, status: .captureStarted, text: nil,
                    generation: generation)
            case .stoppedPrevious:
                // This press only stopped the old recording and does not confirm a new candidate.
                screenOtherRound = nil
            }
        } catch {
            screenOtherRound = nil
            logHandler("Screen Other dictation failed to start: \(error)", .warning)
            sendScreenOtherResult(
                candidate, taskID: taskID, status: .failed, text: nil, generation: generation)
        }
        return true
    }

    /// The candidate must land on an answerable question of some published card and point to the Other option.
    private func screenOtherTaskID(for candidate: USBInputReport.OtherCandidate, in context: Context) -> UInt64? {
        let matches = context.snapshot.presences.values.compactMap { presence -> UInt64? in
            guard presence.currentMainTurn != nil else { return nil }
            let taskID = TaskCardInteractionIdentifiers.taskID(
                for: AgentMonitorDisplayProjection.cardID(for: presence.id))
            guard let binding = context.bindings.binding(forTaskID: taskID),
                  binding.kind == .waiting,
                  binding.waiting?.metadata?.completingOnMac != true,
                  !hostSessionHandoff.controlsWaitingScroll(taskID: taskID),
                  binding.waitingID == candidate.waitingID,
                  binding.options.contains(where: {
                      $0.id == candidate.optionID && $0.kind == .other
                  }) else { return nil }
            return taskID
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private func finishScreenOtherDictation(
        _ candidate: USBInputReport.OtherCandidate,
        completion: VoiceSessionCompletion,
        current: @MainActor () -> Context?
    ) {
        guard let round = screenOtherRound, round.candidate == candidate else { return }
        screenOtherRound = nil
        guard case .deliveredToScreen(let result) = completion.kind else {
            sendScreenOtherResult(
                candidate, taskID: round.taskID, status: .failed, text: nil,
                generation: round.generation, awaiting: round.startSend)
            return
        }
        let text = result.original.replacingOccurrences(of: "\u{0}", with: "")
        let byteCount = text.utf8.count
        guard (1...USBOtherDictationResult.maximumTextBytes).contains(byteCount) else {
            logHandler(
                "Screen Other answer is \(byteCount) bytes; the device limit is \(USBOtherDictationResult.maximumTextBytes)",
                .warning)
            sendScreenOtherResult(
                candidate, taskID: round.taskID, status: .failed, text: nil,
                generation: round.generation, awaiting: round.startSend)
            return
        }
        guard let context = current(), screenOtherTaskID(for: candidate, in: context) != nil,
              questionWorkflow.stageOtherDictation(
                  taskID: round.taskID,
                  waitingID: candidate.waitingID,
                  optionID: candidate.optionID,
                  round: candidate.round,
                  text: text,
                  snapshot: context.snapshot) else {
            logHandler("dropped Screen Other answer: the question moved on", .warning)
            sendScreenOtherResult(
                candidate, taskID: round.taskID, status: .failed, text: nil,
                generation: round.generation, awaiting: round.startSend)
            return
        }
        sendScreenOtherResult(
            candidate, taskID: round.taskID, status: .finalText, text: text,
            generation: round.generation, awaiting: round.startSend)
    }

    /// `0x29` belongs only to the connection generation at which the candidate arrived; within the same round the round-open confirmation is written first, and the terminal state waits for it to finish.
    private func sendScreenOtherResult(
        _ candidate: USBInputReport.OtherCandidate,
        taskID: UInt64,
        status: USBOtherDictationResult.Status,
        text: String?,
        generation: EndpointBindingGeneration,
        awaiting pending: Task<Void, Never>? = nil
    ) {
        let result = USBOtherDictationResult(
            taskID: taskID, waitingID: candidate.waitingID, optionID: candidate.optionID,
            round: candidate.round, status: status, text: text)
        let transport = transport
        let log = logHandler
        let task = Task {
            await pending?.value
            do {
                try await transport.sendOtherDictationResult(result, expectedGeneration: generation)
            } catch {
                log("failed to report Screen Other dictation: \(error)", .warning)
            }
        }
        if status == .captureStarted {
            screenOtherRound?.startSend = task
        }
    }
}
