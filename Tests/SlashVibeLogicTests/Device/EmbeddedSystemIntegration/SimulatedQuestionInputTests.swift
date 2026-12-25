import Testing
import SlashVibeDeviceProtocols
@testable import SlashVibeApplication

@Suite
struct SimulatedQuestionInputTests {
    @Test func overlappingSendAndCancelReturnToTheirOwnPresses() {
        var question = SimulatedQuestionInput()
        let send = question.route(.key2Down, waiting: true, dictating: false)
        let cancel = question.route(.key3Down, waiting: true, dictating: true)
        let repeated = question.route(.key2Down, waiting: true, dictating: true)
        let sendRelease = question.route(.key2Up, waiting: true, dictating: true)
        let cancelRelease = question.route(.key3Up, waiting: true, dictating: false)
        #expect(send == .firmware && sendRelease == .firmware)
        #expect(cancel == .host && cancelRelease == .host)
        #expect(repeated == .neither)
    }
}
