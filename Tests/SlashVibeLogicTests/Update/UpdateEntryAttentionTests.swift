import SlashVibeApplication
import Testing

/// Update entry attention dot: lit only when an update can run right now.
@Suite
struct UpdateEntryAttentionTests {
    @Test(arguments: [true, false])
    func appUpdateIsActionableWithOrWithoutDevice(deviceConnected: Bool) {
        #expect(UpdateEntryAttention.isActionable(badge: .app, deviceConnected: deviceConnected))
    }

    @Test
    func firmwareUpdateNeedsAConnectedDevice() {
        #expect(UpdateEntryAttention.isActionable(badge: .firmware, deviceConnected: true))
        #expect(!UpdateEntryAttention.isActionable(badge: .firmware, deviceConnected: false))
    }

    @Test(arguments: [true, false])
    func noBadgeIsNeverActionable(deviceConnected: Bool) {
        #expect(!UpdateEntryAttention.isActionable(badge: nil, deviceConnected: deviceConnected))
    }
}
