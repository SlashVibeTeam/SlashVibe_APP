import SlashVibeDomain
import SwiftUI

/// Context switches of a speech recognition plugin (Screen context, OCR, hot words): managed by the host per plugin id, and every speech recognition plugin has them,
/// shown as the same copy in the plugin management "Settings" tab and in Settings › Voice. Screen context and OCR take effect only when the global switch is on:
/// when the global switch is off they are grayed out and shown as "Off", with the reason written below the row. OCR is shown the same way
/// while a Screen Recording grant waits for a restart. Needs the app services and the permission monitor in the environment.
struct SpeechPluginContextSwitchRows: View {
    let pluginID: String
    @ObservedObject var speechSettings: SpeechSettingsStore
    @EnvironmentObject var appServices: AppServices
    @EnvironmentObject var permissions: OnboardingPermissionMonitor

    var body: some View {
        let switches = speechSettings.contextSwitches(pluginID: pluginID)
        let waiting = appServices.onboarding.offersScreenRecordingRestart(for: permissions.screenRecording)
        VStack(spacing: 0) {
            row(L10n.AppVoice.voiceAppContextAXTitle, isOn: switches.screenContext,
                globalOn: speechSettings.useAXApplicationContext) { $0.screenContext = $1 }
            row(L10n.AppVoice.voiceAppContextOCRTitle, isOn: switches.screenOCR,
                globalOn: speechSettings.useScreenOCRContext, waitingForRestart: waiting) { $0.screenOCR = $1 }
            row(AppCopy.pluginsSpeechHotwords, isOn: switches.hotwords, globalOn: true) { $0.hotwords = $1 }
        }
    }

    private func row(
        _ title: String, isOn: Bool, globalOn: Bool, waitingForRestart: Bool = false,
        update: @escaping (inout SpeechPluginContextSwitches, Bool) -> Void
    ) -> some View {
        let available = globalOn && !waitingForRestart
        let hint: String? = waitingForRestart ? CreatorCopy.restartHint
            : globalOn ? nil : AppCopy.pluginsSwitchOffInVoiceSettings(title)
        return SVSettingsRow(title: title, hint: hint, hintBelow: true) {
            SVSwitch(isOn: Binding(get: { available && isOn }, set: { on in
                var next = speechSettings.contextSwitches(pluginID: pluginID)
                update(&next, on)
                speechSettings.setContextSwitches(next, pluginID: pluginID)
            }), label: title, disabled: !available)
        }
    }
}
