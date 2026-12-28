import SlashVibeDomain
import Testing

@Suite
struct HookAdapterRejectionTests {
    @Test(arguments: [("Notification", "Notification"), ("PRIVATE-MARKER", "other")])
    func unknownEventIsNamedInTheLogOnlyWhenTheAgentsDefineIt(name: String, logged: String) {
        let rejection = HookAdapterRejection.unknownEvent(frameID: "frame", name: name)

        #expect(rejection.reason == "unknown hook_event_name: \(name)")
        #expect(rejection.logReason == "unknown hook_event_name: \(logged)")
    }
}
