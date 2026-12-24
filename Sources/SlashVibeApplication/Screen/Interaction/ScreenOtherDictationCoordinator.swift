import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Owns the voice callback and orders its confirmation and terminal result. The Screen
/// workflow authorizes the candidate both before capture and at backfill.
@MainActor
final class ScreenOtherDictationCoordinator {
    private let transport: any ScreenOtherDictationResultPort
    private let questionWorkflow: ScreenQuestionWorkflow
    private let hostSessionHandoff: HostSessionHandoffCoordinator
    private let logHandler: @Sendable (String, LogLevel) -> Void
    private let voicePort: (any ScreenOtherDictationPort)?

    /// The device can reuse every candidate field after a reset. Each acceptance gets a
    /// distinct identity even on the same connection.
    private final class Round {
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
        voicePort: (any ScreenOtherDictationPort)?,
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
        active = nil
    }

    /// Only a repeated press can stop an existing capture. Consume rejected candidates
    /// so they can never fall through to a paste into the foreground application.
    func begin(
        _ candidate: USBInputReport.OtherCandidate,
        generation: EndpointBindingGeneration,
        current: @escaping @MainActor () -> AgentMonitorSnapshot?
    ) -> Bool {
        guard active == nil else { return false }
        guard let port = voicePort, let snapshot = current(),
              let target = questionWorkflow.otherTarget(for: candidate, snapshot: snapshot),
              !hostSessionHandoff.controlsWaitingScroll(taskID: target.taskID) else {
            logHandler("rejected Screen Other candidate: not on the current published question", .warning)
            return true
        }
        let round = Round(candidate, target: target, generation: generation)
        active = round
        do {
            let start = try port.beginScreenOtherDictation { [weak self] completion in
                guard let self, self.active === round else { return }
                // The port can finish synchronously. Confirm acceptance before sending a result.
                if round.startSend == nil {
                    round.earlyCompletion = completion
                } else {
                    self.finish(round, completion: completion, current: current)
                }
            }
            guard active === round else { return true }
            switch start {
            case .started:
                round.startSend = send(round, status: .captureStarted)
                if let completion = round.earlyCompletion {
                    finish(round, completion: completion, current: current)
                }
            case .stoppedPrevious:
                active = nil
            }
        } catch {
            guard active === round else { return true }
            active = nil
            logHandler("Screen Other dictation failed to start: \(error)", .warning)
            send(round, status: .failed)
        }
        return true
    }

    private func finish(
        _ round: Round,
        completion: VoiceSessionCompletion,
        current: @MainActor () -> AgentMonitorSnapshot?
    ) {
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
        guard let snapshot = current(),
              !hostSessionHandoff.controlsWaitingScroll(taskID: round.target.taskID),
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
