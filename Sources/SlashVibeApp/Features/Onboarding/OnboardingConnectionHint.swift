import SlashVibeApplication
import SwiftUI

/// Uses the same fresh P4/RX/TX evidence as Dashboard; no separate connection truth.
struct OnboardingConnectionHint: View {
    @ObservedObject var device: DisplayCoordinator
    @ObservedObject var power: TXPowerCoordinator
    @Environment(\.locale) private var interfaceLocale

    var body: some View {
        let _ = interfaceLocale
        Text(message).foregroundStyle(confirmed || power.snapshot.state == .paused ? Theme.Colors.logoAccent : Theme.Colors.error)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var confirmed: Bool {
        OnboardingFlowGate.connectionConfirmed(
            state: device.connectionState, hasVerifiedDeviceCommunication: power.hasVerifiedDeviceCommunication)
    }

    private var message: String {
        if confirmed { return OnboardingCopy.autoContinue }
        guard device.connectionState.phase == .ready else { return OnboardingCopy.connectDevice }
        if power.snapshot.state == .paused { return CreatorCopy.checkingDevice }
        return OnboardingCopy.connectController
    }
}
