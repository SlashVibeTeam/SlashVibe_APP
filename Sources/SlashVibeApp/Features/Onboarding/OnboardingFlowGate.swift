import SlashVibeApplication
import SlashVibeDeviceProtocols

/// Page and notice selection for the onboarding shell. Only `.preparation`
/// has the setup pages; a lost device or permission later pauses the
/// current lesson in place and resumes it once restored.
enum OnboardingFlowGate {
    enum Notice: Equatable { case none, reconnect, missingPermissions }

    /// The pages of the `.preparation` step, in the order the user meets them. They are not tutorial
    /// steps: checkpoints store the raw values of `DeviceTutorialCoordinator.Step`.
    enum PreparationPage: Int, CaseIterable { case account, permissions, agents }

    /// Nil outside `.preparation`. The account page leaves on its own once signed in;
    /// `accountSkipped` records that Next left it signed out, `permissionsPassed` that the
    /// permission page was left.
    static func preparationPage(step: DeviceTutorialCoordinator.Step, isPreview: Bool, signedIn: Bool,
                                accountSkipped: Bool, permissionsPassed: Bool) -> PreparationPage? {
        guard step == .preparation else { return nil }
        if isPreview { return .permissions }
        if !signedIn && !accountSkipped { return .account }
        return permissionsPassed ? .agents : .permissions
    }

    /// The permission page leaves without Next once everything it asks for is there.
    /// No other page does.
    static func continuesAutomatically(page: PreparationPage?, allPermissions: Bool,
                                       connectionConfirmed: Bool, sceneActive: Bool) -> Bool {
        page == .permissions && allPermissions && connectionConfirmed && sceneActive
    }

    /// Where Back leads from the agents page: the permission page, unless it would continue by
    /// itself again at once; then an account page that Next left signed out; else nowhere.
    static func agentsBackTarget(allPermissions: Bool, connectionConfirmed: Bool,
                                 returnsToAccount: Bool) -> PreparationPage? {
        let bouncesBack = continuesAutomatically(page: .permissions, allPermissions: allPermissions,
                                                 connectionConfirmed: connectionConfirmed, sceneActive: true)
        if !bouncesBack { return .permissions }
        return returnsToAccount ? .account : nil
    }

    /// Share of the flow reached. Every preparation page and every later step takes one slot,
    /// so the bar moves on every page, whether or not the account page was shown.
    /// `page` is nil exactly when `step` is past `.preparation`.
    static func progress(step: DeviceTutorialCoordinator.Step, page: PreparationPage?) -> Double {
        let pages = PreparationPage.allCases.count
        // The preparation pages stand in for the one `.preparation` step.
        let slots = DeviceTutorialCoordinator.Step.allCases.count - 1 + pages
        let reached = page.map { $0.rawValue + 1 } ?? step.rawValue + pages
        return Double(reached) / Double(slots)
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
