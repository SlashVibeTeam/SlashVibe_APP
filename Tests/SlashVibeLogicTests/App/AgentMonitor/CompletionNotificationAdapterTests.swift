import SlashVibeApplication
import SlashVibeDomain
import Testing

@Suite
struct CompletionNotificationAdapterTests {
    @Test
    func shutdownDeliversQueuedNotificationsAndClosesExistingAndLateSubscriptions() async {
        let adapter = CompletionNotificationAdapter()
        let first = await adapter.makeEventsStream()
        let second = await adapter.makeEventsStream()
        let id = TurnID(sessionID: SessionID(product: .codex, productSessionID: "run"), turnKey: "one")
        await adapter.remove(turnID: id)
        await adapter.shutdown()
        let late = await adapter.makeEventsStream()
        await adapter.remove(turnID: id)

        for stream in [first, second] {
            var events = stream.makeAsyncIterator()
            #expect(await events.next() == .remove(id))
            #expect(await events.next() == nil)
        }
        var afterShutdown = late.makeAsyncIterator()
        #expect(await afterShutdown.next() == nil)
    }
}
