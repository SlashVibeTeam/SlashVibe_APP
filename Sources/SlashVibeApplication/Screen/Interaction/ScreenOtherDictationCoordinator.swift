import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Synchronous state owned alongside the Screen's question workflow. Only a round ID
/// crosses the recording boundary. Admission and completion each ask for live authority.
final class ScreenOtherDictationCoordinator {
    private let transport: any ScreenOtherDictationResultPort
    private let questionWorkflow: ScreenQuestionWorkflow
    private let logHandler: @Sendable (String, LogLevel) -> Void

    /// The device can reuse every candidate field after a reset. Each acceptance gets a
    /// distinct identity even on the same connection.
    private final class Round {
        let id = UUID()
        let candidate: USBInputReport.OtherCandidate
        let target: USBInputReport.Target
        let generation: EndpointBindingGeneration
        var startSend: Task<Void, Never>?
        var earlyCompletion: VoiceSessionCompletion?

        init(_ candidate: USBInputReport.OtherCandidate, target: USBInputReport.Target,
             generation: EndpointBindingGeneration) {
            self.candidate = candidate
            self.target = target
            self.generation = generation
        }
    }
    private var active: Round?

    init(
        transport: any ScreenOtherDictationResultPort,
        questionWorkflow: ScreenQuestionWorkflow,
        logHandler: @escaping @Sendable (String, LogLevel) -> Void
    ) {
        self.transport = transport
        self.questionWorkflow = questionWorkflow
        self.logHandler = logHandler
    }

    func reset() {
        active = nil
    }

    /// Rejected or repeated candidates never grant a new recording to the press.
    /// They cannot fall through to a paste into the foreground application.
    func begin(
        _ candidate: USBInputReport.OtherCandidate,
        generation: EndpointBindingGeneration,
        current: (UInt64) -> AgentMonitorSnapshot?,
        start: (UUID) throws -> ScreenOtherStart
    ) -> UUID? {
        guard active == nil else { return nil }
        guard let displayed = questionWorkflow.bindings.otherTarget(for: candidate),
              let snapshot = current(displayed.taskID),
              let target = questionWorkflow.otherTarget(for: candidate, snapshot: snapshot) else {
            logHandler("rejected Screen Other candidate: not on the current published question", .warning)
            return nil
        }
        let round = Round(candidate, target: target, generation: generation)
        active = round
        do {
            let result = try start(round.id)
            guard active === round else { return nil }
            switch result {
            case .started(let capture):
                round.startSend = send(round, status: .captureStarted)
                if let completion = round.earlyCompletion {
                    complete(round.id, completion: completion, current: current)
                }
                return capture
            case .stoppedPrevious:
                active = nil
            }
        } catch {
            guard active === round else { return nil }
            active = nil
            logHandler("Screen Other dictation failed to start: \(error)", .warning)
            send(round, status: .failed)
        }
        return nil
    }

    func complete(
        _ id: UUID,
        completion: VoiceSessionCompletion,
        current: (UInt64) -> AgentMonitorSnapshot?
    ) {
        guard let round = active, round.id == id else { return }
        // A synchronous terminal callback cannot overtake the acceptance or
        // confirm a press which only stopped the preceding capture.
        guard round.startSend != nil else {
            if round.earlyCompletion == nil { round.earlyCompletion = completion }
            return
        }
        active = nil
        guard case .deliveredToScreen(let result) = completion.kind else {
            send(round, status: .failed)
            return
        }
        let text = result.original.replacingOccurrences(of: "\u{0}", with: "")
        let byteCount = text.utf8.count
        guard (1...USBOtherDictationResult.maximumTextBytes).contains(byteCount) else {
            logHandler(
                "Screen Other answer is \(byteCount) bytes; the device limit is \(USBOtherDictationResult.maximumTextBytes)",
                .warning)
            send(round, status: .failed)
            return
        }
        guard let snapshot = current(round.target.taskID),
              questionWorkflow.stageOtherDictation(
                  round.candidate, for: round.target, text: text, snapshot: snapshot) else {
            logHandler("dropped Screen Other answer: the question moved on", .warning)
            send(round, status: .failed)
            return
        }
        send(round, status: .finalText, text: text)
    }

    /// Write the start confirmation before any terminal state on this connection.
    @discardableResult
    private func send(
        _ round: Round, status: USBOtherDictationResult.Status, text: String? = nil
    ) -> Task<Void, Never> {
        let candidate = round.candidate
        let result = USBOtherDictationResult(
            taskID: round.target.taskID, waitingID: candidate.waitingID, optionID: candidate.optionID,
            round: candidate.round, status: status, text: text)
        return Task { [pending = round.startSend, generation = round.generation, transport, logHandler] in
            await pending?.value
            do {
                try await transport.sendOtherDictationResult(result, expectedGeneration: generation)
            } catch {
                logHandler("failed to report Screen Other dictation: \(error)", .warning)
            }
        }
    }
}
