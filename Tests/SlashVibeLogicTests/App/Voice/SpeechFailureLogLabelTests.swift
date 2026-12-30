import Foundation
import SlashVibeDomain
import Testing

@Suite
struct SpeechFailureLogLabelTests {
    @Test(arguments: [
        SpeechFailure.server(code: "PROBE_CODE", message: "PRIVATE-MARKER"),
        SpeechSessionStartError.server(code: "PROBE_CODE", message: "PRIVATE-MARKER"),
        SpeechCapabilitiesError.server(code: "PROBE_CODE", message: "PRIVATE-MARKER"),
        SceneRulesError.server(code: "PROBE_CODE", message: "PRIVATE-MARKER"),
    ] as [any Error & Sendable])
    func serverErrorIsLabelledByItsCodeAlone(error: any Error & Sendable) {
        #expect(SpeechFailure.logLabel(for: error) == "server(code: PROBE_CODE)")
    }

    @Test
    func errorOfAnUnknownTypeIsLabelledWithoutItsDescription() {
        let error = NSError(domain: "probe", code: 7, userInfo: [NSLocalizedDescriptionKey: "PRIVATE-MARKER"])

        #expect(SpeechFailure.logLabel(for: error) == "probe 7")
    }

    @Test
    func errorWithoutOutsideTextKeepsItsCaseName() {
        #expect(SpeechFailure.logLabel(for: SpeechFailure.finalizeTimeout) == "finalizeTimeout")
    }
}
