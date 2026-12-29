import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

@Suite
struct OnScreenPushToTalkSourceTests {
    @Test
    func aQuickPressAndReleaseReachTheReaderInOrderEvenAfterTheButtonSourceCloses() async {
        let events: AsyncStream<PhysicalControlEvent>
        do {
            let source = OnScreenPushToTalkSource()
            events = source.events
            source.sendPressed()
            source.sendReleased()
        }
        var kinds: [PhysicalControlEventKind] = []
        for await event in events {
            #expect(event.source == .onScreenButton)
            kinds.append(event.kind)
        }
        #expect(kinds == [.pushToTalkPressed, .pushToTalkReleased])
    }
}
