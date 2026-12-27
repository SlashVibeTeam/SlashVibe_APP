import Testing
@testable import SlashVibeApplication

@Suite(.timeLimit(.minutes(1)))
struct AsyncStreamFanoutTests {
    @Test
    func slowObserversCatchUpWithoutTakingUpdatesFromOtherObservers() async {
        let states = AsyncStreamFanout<Int>(retainsLatest: true)
        states.yield(1)
        var fast = states.subscribe(.bufferingNewest(1)).makeAsyncIterator()
        var slow = states.subscribe(.bufferingNewest(1)).makeAsyncIterator()
        #expect(await fast.next() == 1)
        states.yield(2)
        #expect(await fast.next() == 2)
        states.yield(3)
        #expect(await fast.next() == 3)
        #expect(await slow.next() == 3)
        #expect(states.retainedValue == 3)
    }

    @Test
    func subscriptionOverlappingACommitCannotMissTheLastState() async {
        let states = AsyncStreamFanout<Int>(retainsLatest: true)
        states.yield(0)
        for value in 1...32 {
            async let subscription = states.subscribe(.bufferingNewest(1))
            states.yield(value)
            // Read only after both registration and the commit have returned.
            var iterator = await subscription.makeAsyncIterator()
            #expect(await iterator.next() == value)
        }
    }

    @Test
    func cancellingOneObserverKeepsOtherEventSubscriptionsLiveWithoutReplayingPastEvents() async {
        let events = AsyncStreamFanout<Int>()
        events.yield(1)
        let cancelled = events.subscribe(.bufferingOldest(2))
        var other = events.subscribe(.bufferingOldest(2)).makeAsyncIterator()
        let reader = Task {
            var iterator = cancelled.makeAsyncIterator()
            return await iterator.next()
        }
        reader.cancel()
        #expect(await reader.value == nil)
        events.yield(2)
        events.yield(3)
        #expect(await other.next() == 2)
        #expect(await other.next() == 3)
    }

    @Test
    func releasingTheProducerDrainsTheLastUpdateAndEndsObservation() async {
        let stream: AsyncStream<Int>
        do {
            let states = AsyncStreamFanout<Int>(retainsLatest: true)
            stream = states.subscribe(.bufferingNewest(1))
            states.yield(42)
        }
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == 42)
        #expect(await iterator.next() == nil)
    }
}
