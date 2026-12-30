import SlashVibeDomain
import SwiftUI

/// Context switches of a speech recognition plugin (Screen context, OCR, hot words): managed by the host per plugin id, and every speech recognition plugin has them,
/// shown as the same copy in the plugin management "Settings" tab and in Settings › Voice. Screen context and OCR take effect only when the global switch is on:
/// when the global switch is off they are grayed out and shown as "Off", with the reason written below the row. OCR is shown the same way
/// while a Screen Recording grant waits for a restart.
struct SpeechPluginContextSwitchRows: View {
    let pluginID: String
    @ObservedObject var speechSettings: SpeechSettingsStore
    @ObservedObject var permissions: OnboardingPermissionMonitor
    let onboarding: OnboardingStateStore

    private var waitingForRestart: Bool {
        onboarding.offersScreenRecordingRestart(for: permissions.screenRecording)
    }

    var screenText: Binding<Bool> {
        binding(\.screenOCR, checking: { permissions.isCheckingScreenRecording }) {
            speechSettings.useScreenOCRContext && !waitingForRestart
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            row(L10n.AppVoice.voiceAppContextAXTitle,
                isOn: binding(\.screenContext, enabled: { speechSettings.useAXApplicationContext }),
                globalOn: speechSettings.useAXApplicationContext)
            row(L10n.AppVoice.voiceAppContextOCRTitle, isOn: screenText,
                globalOn: speechSettings.useScreenOCRContext, waitingForRestart: waitingForRestart)
                .disabled(permissions.isCheckingScreenRecording)
            row(AppCopy.pluginsSpeechHotwords, isOn: binding(\.hotwords), globalOn: true)
        }
    }

    /// A control from before the return from System Settings can still deliver its action after the grant.
    private func binding(
        _ key: WritableKeyPath<SpeechPluginContextSwitches, Bool>,
        checking: @escaping () -> Bool = { false }, enabled: @escaping () -> Bool = { true }
    ) -> Binding<Bool> {
        Binding(get: {
            enabled() && speechSettings.contextSwitches(pluginID: pluginID)[keyPath: key]
        }, set: { on in
            guard enabled(), !checking() else { return }
            var next = speechSettings.contextSwitches(pluginID: pluginID)
            next[keyPath: key] = on
            speechSettings.setContextSwitches(next, pluginID: pluginID)
        })
    }

    private func row(
        _ title: String, isOn: Binding<Bool>, globalOn: Bool, waitingForRestart: Bool = false
    ) -> some View {
        let available = globalOn && !waitingForRestart
        let hint: String? = waitingForRestart ? CreatorCopy.restartHint
            : globalOn ? nil : AppCopy.pluginsSwitchOffInVoiceSettings(title)
        return SVSettingsRow(title: title, hint: hint, hintBelow: true) {
            SVSwitch(isOn: isOn, label: title, disabled: !available)
        }
    }
}
