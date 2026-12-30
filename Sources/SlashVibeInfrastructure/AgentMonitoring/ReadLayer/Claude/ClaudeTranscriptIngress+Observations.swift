import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// The session-level observations the ingress builds itself, beside what the transcript parser produces. All are
/// persisted evidence.
extension ClaudeTranscriptIngress {

    static func endedObservation(_ sessionKey: String, now: Date) -> AgentObservation {
        sessionObservation(sessionKey, .ended, occurredAt: now, observedAt: now)
    }

    static func descriptorUpdate(
        _ sessionID: SessionID, title: String?, cwd: String?, _ now: Date
    ) -> AgentObservation {
        AgentObservation(
            sessionID: sessionID, occurredAt: now, observedAt: now,
            evidence: .persistedRecord,
            payload: .session(.descriptor(SessionDescriptorObservation(
                title: title, workingDirectory: cwd))))
    }

    static func sessionObservation(
        _ sessionKey: String, _ report: SessionObservation, occurredAt: Date, observedAt: Date
    ) -> AgentObservation {
        AgentObservation(
            sessionID: SessionID(product: .claudeCode, productSessionID: sessionKey),
            occurredAt: occurredAt, observedAt: observedAt,
            evidence: .persistedRecord, payload: .session(report))
    }
}
