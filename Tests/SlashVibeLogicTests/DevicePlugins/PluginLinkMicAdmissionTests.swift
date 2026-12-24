import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// Invariants of microphone downlink admission (the "stale means dropped" of plugin-link-v1"Audio channel · Delivery principles"):
/// at most 1 frame in flight, only the latest candidate is kept while in flight, and a replaced frame is not written out.
@Suite
struct PluginLinkMicAdmissionTests {
    @Test
    func keepsOnlyTheNewestCandidateWhileAFrameIsInFlight() {
        let grant = DeviceMicSubscription(link: DevicePluginLink("plug.a"), origin: .deviceMic)
        var admission = PluginLinkMicAdmission()
        #expect(admission.offer(Data([1]), to: grant) == Data([1]))
        #expect(admission.offer(Data([2]), to: grant) == nil)
        #expect(admission.offer(Data([3]), to: grant) == nil)
        #expect(admission.replacedCount == 1)

        // After a write completes only the latest candidate is released; with no candidate, in-flight returns to zero and the next frame is written out on the spot.
        #expect(admission.writeFinished() == Data([3]))
        #expect(admission.writeFinished() == nil)
        #expect(admission.offer(Data([4]), to: grant) == Data([4]))
    }

    @Test(.bug(id: "mic-revoked-candidate", "A queued audio frame must not survive its subscription"))
    func revokingAccessDropsTheCandidateButAllowsANewSubscription() {
        let link = DevicePluginLink("plug.a")
        let grant = DeviceMicSubscription(link: link, origin: .deviceMic)
        var admission = PluginLinkMicAdmission()
        #expect(admission.offer(Data([1]), to: grant) == Data([1]))
        #expect(admission.offer(Data([2]), to: grant) == nil)
        grant.revoke()
        #expect(admission.writeFinished() == nil)
        let next = DeviceMicSubscription(link: link, origin: .systemMic)
        #expect(admission.offer(Data([3]), to: next) == Data([3]))
    }
}
