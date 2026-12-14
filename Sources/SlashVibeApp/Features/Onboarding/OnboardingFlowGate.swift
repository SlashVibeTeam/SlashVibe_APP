import SlashVibeApplication
import SlashVibeDeviceProtocols

/// Page and notice selection for the onboarding shell. Only `.preparation`
/// shows the permission page; a lost device or permission later pauses the
/// current lesson in place and resumes it once restored.
enum OnboardingFlowGate {
    enum Notice: Equatable { case none, reconnect, missingPermissions }

    static func showsPermissions(step: DeviceTutorialCoordinator.Step) -> Bool {
        step == .preparation
    }

    /// The account page comes first on the preparation step and leaves on its own once
    /// signed in. `passed` records that Next left it signed out.
    static func showsAccount(step: DeviceTutorialCoordinator.Step, isPreview: Bool,
                             signedIn: Bool, passed: Bool) -> Bool {
        step == .preparation && !isPreview && !signedIn && !passed
    }

    /// Share of the flow reached. The account page and every step take one slot
    /// each, so the bar moves on every page, whether or not the account page was shown.
    static func progress(step: DeviceTutorialCoordinator.Step, onAccountPage: Bool) -> Double {
        let slots = Double(DeviceTutorialCoordinator.Step.allCases.count + 1)
        return onAccountPage ? 1 / slots : Double(step.rawValue + 2) / slots
    }

    /// Next never waits for permissions or the device; lessons that need them
    /// explain what is missing instead.
    static func canGoForward(step: DeviceTutorialCoordinator.Step, isPreview: Bool) -> Bool {
        isPreview || step != .complete
    }

    /// Every lesson needs the device; voice also needs the microphone. Device keys
    /// do not depend on Accessibility, which only limits session jumps and
    /// inserting voice text into other apps. Screen Recording only adds context.
    static func practiceReady(step: DeviceTutorialCoordinator.Step, deviceReady: Bool,
                              microphone: Bool) -> Bool {
        deviceReady && (step != .voice || microphone)
    }

    /// Any missing permission is named on every lesson, including Screen
    /// Recording, which does not pause practice but still limits SlashVibe.
    static func notice(step: DeviceTutorialCoordinator.Step, isPreview: Bool,
                       deviceReady: Bool, missingPermissions: Bool) -> Notice {
        guard !isPreview, step != .preparation, step != .complete else { return .none }
        if !deviceReady { return .reconnect }
        return missingPermissions ? .missingPermissions : .none
    }

    /// First-run connection confirmation. A real device counts as communication verified only after the battery level is read; a loopback endpoint (simulated device) is inside the host
    /// process and has no battery to read, so it is confirmed as soon as the endpoint is ready.
    static func connectionConfirmed(state: ScreenConnectionState,
                                    hasVerifiedDeviceCommunication: Bool) -> Bool {
        state.phase == .ready && (state.isLoopback || hasVerifiedDeviceCommunication)
    }
}
