import AppKit
import SwiftUI
import Testing
@testable import SlashVibeApp

private let accessibilityPane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
private let screenPane = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"

enum VoiceContextSwitch: CaseIterable {
    case pluginAX, cloudAX, pluginOCR, cloudOCR
}

@Suite(.serialized)
@MainActor
struct VoiceContextPermissionTests {
    @Test(.bug(id: "voice-context-switch-dead-after-prompt",
               "A context switch did nothing once the one-time system prompt had been used"),
          arguments: [
              (VoiceContextSwitch.pluginAX, OnboardingSettingsGuide.Permission.accessibility, accessibilityPane),
              (.cloudAX, .accessibility, accessibilityPane),
              (.pluginOCR, .screen, screenPane),
              (.cloudOCR, .accessibility, accessibilityPane),
          ])
    func aRefusedSwitchStaysOffAndOpensSettingsOnEveryAttempt(
        contextSwitch: VoiceContextSwitch, missing: OnboardingSettingsGuide.Permission, pane: String
    ) {
        let page = VoicePage()
        defer { page.leave() }

        page.turn(contextSwitch, on: true)
        #expect(page.openedPanes == [pane])
        #expect(page.permissions.guidedPermission == missing)
        #expect(!page.isOn(contextSwitch))

        page.turn(contextSwitch, on: true)
        #expect(page.openedPanes == [pane, pane])
        #expect(!page.isOn(contextSwitch))
    }

    @Test(arguments: [
        (VoiceContextSwitch.pluginAX, true, false),
        (.cloudAX, true, false),
        (.pluginOCR, false, true),
        (.cloudOCR, true, true),
    ])
    func aSwitchTurnsOnInPlaceWhenItsOwnPermissionsAreGranted(
        contextSwitch: VoiceContextSwitch, accessibility: Bool, screenRecording: Bool
    ) {
        let page = VoicePage(accessibility: accessibility, screenRecording: screenRecording)
        defer { page.leave() }

        page.turn(contextSwitch, on: true)

        #expect(page.isOn(contextSwitch))
        #expect(page.openedPanes.isEmpty)
        #expect(page.permissions.guidedPermission == nil)
    }

    @Test(arguments: VoiceContextSwitch.allCases)
    func aGrantArrivingLaterLeavesTheSwitchOff(contextSwitch: VoiceContextSwitch) {
        let page = VoicePage()
        defer { page.leave() }
        page.turn(contextSwitch, on: true)

        page.mac.accessibility = true
        page.mac.screenRecording = true
        page.permissions.poll()

        #expect(!page.isOn(contextSwitch))
    }

    @Test func cloudScreenTextAsksForAccessibilityThenScreenRecording() {
        let page = VoicePage()
        defer { page.leave() }
        page.turn(.cloudOCR, on: true)

        page.mac.accessibility = true
        page.turn(.cloudOCR, on: true)

        #expect(page.openedPanes == [accessibilityPane, screenPane])
        #expect(page.permissions.guidedPermission == .screen)
        #expect(!page.isOn(.cloudOCR))
    }

    @Test(arguments: [VoiceContextSwitch.pluginOCR, .cloudOCR])
    func aScreenTextSwitchStaysOffWhileScreenRecordingWaitsForARestart(contextSwitch: VoiceContextSwitch) {
        let page = VoicePage(accessibility: true, screenRecording: true, screenRecordingAtLaunch: false)
        defer { page.leave() }

        page.turn(contextSwitch, on: true)

        #expect(!page.isOn(contextSwitch))
        #expect(page.model.screenRecordingNeedsRestart)
        #expect(page.openedPanes.isEmpty)
    }

    @Test(arguments: [VoiceContextSwitch.pluginOCR, .cloudOCR], [false, true])
    func aSavedScreenTextSwitchShowsOffOnlyWhileScreenRecordingWaitsForARestart(
        contextSwitch: VoiceContextSwitch, grantedAtLaunch: Bool
    ) {
        let page = VoicePage(accessibility: true, screenRecording: true, screenRecordingAtLaunch: grantedAtLaunch)
        defer { page.leave() }

        page.save(contextSwitch, on: true)

        #expect(page.model.showsScreenTextOn(saved: page.isOn(contextSwitch)) == grantedAtLaunch)
        #expect(page.isOn(contextSwitch))
    }

    @Test(arguments: VoiceContextSwitch.allCases)
    func aSwitchTurnsOffWithoutItsPermissions(contextSwitch: VoiceContextSwitch) {
        let page = VoicePage(accessibility: true, screenRecording: true)
        defer { page.leave() }
        page.turn(contextSwitch, on: true)
        page.mac.accessibility = false
        page.mac.screenRecording = false

        page.turn(contextSwitch, on: false)

        #expect(!page.isOn(contextSwitch))
        #expect(page.openedPanes.isEmpty)
    }

    @Test(.bug(id: "plugin-ocr-grant-after-return", "An earlier control could change a saved preference during restart"),
          arguments: [false, true], [false, true])
    func returningWithAScreenGrantLocksThePluginSwitchWithoutChangingItsPreference(
        saved: Bool, firstCheckPending: Bool
    ) async throws {
        let mac = FakeMac()
        let firstCheck = AsyncStream<Bool>.makeStream()
        defer { firstCheck.continuation.finish() }
        let permissions = OnboardingPermissionMonitor(
            openSettingsPane: { mac.openedPanes.append($0.absoluteString) },
            accessibilityCheck: { true }, screenRecordingCheck: { false },
            freshScreenRecordingCheck: {
                mac.freshChecks += 1
                if firstCheckPending && mac.freshChecks == 1 {
                    for await result in firstCheck.stream { return result }
                    return false
                }
                return mac.screenRecording
            })
        let defaults = makeEphemeralDefaults().defaults
        let settings = SpeechSettingsStore(defaults: defaults)
        let onboarding = OnboardingStateStore(defaults: defaults, screenRecordingGrantedAtLaunch: false)
        let plugin = "example.speech"
        settings.setUseScreenOCRContext(true)
        var switches = settings.contextSwitches(pluginID: plugin)
        switches.screenOCR = saved
        settings.setContextSwitches(switches, pluginID: plugin)
        let rows = SpeechPluginContextSwitchRows(pluginID: plugin, speechSettings: settings,
                                                 permissions: permissions, onboarding: onboarding)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: rows.modifier(PagePermissionPolling(permissions: permissions)))
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        try #require(await eventuallyHolds("First check on entering Plugins") { await mac.freshChecks > 0 })
        let earlierControl = rows.screenText
        try #require(earlierControl.wrappedValue == saved)

        mac.screenRecording = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        firstCheck.continuation.yield(false)
        // A control can deliver its pending edit before the fresh process has replied.
        earlierControl.wrappedValue = !saved
        #expect(settings.contextSwitches(pluginID: plugin).screenOCR == saved)
        try #require(await eventuallyHolds("The shared monitor sees the grant on return") {
            await permissions.screenRecording == .granted
        })

        #expect(!rows.screenText.wrappedValue)
        earlierControl.wrappedValue = !saved
        #expect(settings.contextSwitches(pluginID: plugin).screenOCR == saved)

        mac.screenRecording = false
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try #require(await eventuallyHolds("Revocation ends the restart wait") {
            await permissions.screenRecording == .denied
        })
        #expect(rows.screenText.wrappedValue == saved)
        rows.screenText.wrappedValue = !saved
        #expect(settings.contextSwitches(pluginID: plugin).screenOCR == !saved)
        #expect(mac.openedPanes.isEmpty)
        #expect(permissions.guidedPermission == nil)
    }
}

/// What the Mac has granted and which panes the app asked it to open.
@MainActor
private final class FakeMac {
    var accessibility = false
    var screenRecording = false
    var freshChecks = 0
    var openedPanes: [String] = []
}

/// The Voice page as Settings assembles it, polling its permissions, with every context switch off.
@MainActor
private struct VoicePage {
    let mac: FakeMac
    let permissions: OnboardingPermissionMonitor
    let model: VoicePageModel
    private let settings: SpeechSettingsStore
    private let owner = UUID()

    var openedPanes: [String] { mac.openedPanes }

    /// - Parameter screenRecordingAtLaunch: nil when the grant has not changed since the app started.
    init(accessibility: Bool = false, screenRecording: Bool = false, screenRecordingAtLaunch: Bool? = nil) {
        let mac = FakeMac()
        mac.accessibility = accessibility
        mac.screenRecording = screenRecording
        self.mac = mac
        permissions = OnboardingPermissionMonitor(
            openSettingsPane: { mac.openedPanes.append($0.absoluteString) },
            accessibilityCheck: { mac.accessibility },
            screenRecordingCheck: { mac.screenRecording },
            freshScreenRecordingCheck: { false })
        settings = SpeechSettingsStore(defaults: makeEphemeralDefaults().defaults)
        // The plugin switches default on.
        settings.setUseAXApplicationContext(false)
        settings.setUseScreenOCRContext(false)
        settings.setCloudAXEnabled(false)
        settings.setCloudOCREnabled(false)
        model = VoicePageModel(
            usageStatsStore: TestUsageStatsStore(),
            capabilitiesProvider: MockCapabilitiesProvider(capabilities: TestFixtures.speechCapabilities()),
            speechSettings: settings,
            permissions: permissions,
            onboarding: OnboardingStateStore(
                defaults: makeEphemeralDefaults().defaults,
                screenRecordingGrantedAtLaunch: screenRecordingAtLaunch ?? screenRecording))
        permissions.startPolling(owner: owner)
    }

    func leave() {
        permissions.stopPolling(owner: owner)
    }

    func turn(_ contextSwitch: VoiceContextSwitch, on enabled: Bool) {
        switch contextSwitch {
        case .pluginAX: model.setUseAXContext(enabled)
        case .cloudAX: model.setCloudAX(enabled)
        case .pluginOCR: model.setUseOCRContext(enabled)
        case .cloudOCR: model.setCloudOCR(enabled)
        }
    }

    /// A preference saved earlier, which no permission check on this page has seen.
    func save(_ contextSwitch: VoiceContextSwitch, on enabled: Bool) {
        switch contextSwitch {
        case .pluginAX: settings.setUseAXApplicationContext(enabled)
        case .cloudAX: settings.setCloudAXEnabled(enabled)
        case .pluginOCR: settings.setUseScreenOCRContext(enabled)
        case .cloudOCR: settings.setCloudOCREnabled(enabled)
        }
    }

    func isOn(_ contextSwitch: VoiceContextSwitch) -> Bool {
        switch contextSwitch {
        case .pluginAX: settings.useAXApplicationContext
        case .cloudAX: settings.snapshot.cloudAXEnabled
        case .pluginOCR: settings.useScreenOCRContext
        case .cloudOCR: settings.snapshot.cloudOCREnabled
        }
    }
}
