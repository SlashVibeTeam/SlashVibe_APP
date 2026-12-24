import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Scene data belongs to the recording's key-down target. The foreground app
/// can veto a collection but can never supply a replacement destination.
public final class SceneEnvironmentCaptureAdapter: CloudWindowSource {
    private let rulesProvider: any SceneRulesSource
    private let focusedElementProvider: any CapturedFocusedElementSource
    private let captureActor = AXCaptureActor()

    public init(
        rulesProvider: any SceneRulesSource,
        focusedElementProvider: any CapturedFocusedElementSource
    ) {
        self.rulesProvider = rulesProvider
        self.focusedElementProvider = focusedElementProvider
    }

    public func captureAppIdentity(includeBrowserURL: Bool) async -> AppIdentity {
        guard let target = focusedElementProvider.capturedSourceApplication(),
              !Task.isCancelled, !target.identity.bundleId.isEmpty else { return AppIdentity(bundleId: "") }

        let identity = target.identity
        guard includeBrowserURL, target.window != nil, AccessibilityPermissionManager.isTrusted() else { return identity }
        let rules = await rulesProvider.currentRules()
        guard focusedElementProvider.isCurrent(target) else { return AppIdentity(bundleId: "") }
        guard rules.browserUrlReaders.contains(where: { $0.lowercased() == identity.bundleId.lowercased() }) else {
            return identity
        }
        let url = await captureActor.readBrowserURL(target: target)
        guard focusedElementProvider.isCurrent(target) else { return AppIdentity(bundleId: "") }
        guard let url, AccessibilityPermissionManager.isTrusted() else { return identity }
        return AppIdentity(bundleId: identity.bundleId, url: url, displayName: identity.displayName)
    }

    public func cloudInputRegion() async -> HostScreenRect? {
        guard let target = focusedElementProvider.capturedSourceApplication(),
              focusedElementProvider.canReadCloudText(target), let focus = target.focus else { return nil }
        let region = await captureActor.inputRegion(target: target, focus: focus)
        return focusedElementProvider.canReadCloudText(target) ? region : nil
    }

    public func cloudText(in region: HostScreenRect) async -> HostScreenTextContext? {
        guard let target = focusedElementProvider.capturedSourceApplication(),
              focusedElementProvider.canReadCloudText(target) else { return nil }
        let rules = await rulesProvider.currentRules()
        guard focusedElementProvider.canReadCloudText(target) else { return nil }
        let text = await captureActor.captureScreenContext(target: target, rules: rules, region: region)
        return focusedElementProvider.canReadCloudText(target) ? text : nil
    }

    public func captureScreenContext() async -> HostScreenTextContext? {
        guard AccessibilityPermissionManager.isTrusted() else {
            SlashVibeLog.log("ax:capture_skipped reason=permission_denied", category: .voice)
            return nil
        }
        guard let target = focusedElementProvider.capturedSourceApplication(),
              target.window != nil, !Task.isCancelled else {
            SlashVibeLog.log("ax:capture_skipped reason=no_target", category: .voice)
            return nil
        }
        let rules = await rulesProvider.currentRules()
        guard focusedElementProvider.isCurrent(target) else { return nil }
        let text = await captureActor.captureScreenContext(target: target, rules: rules)
        guard focusedElementProvider.isCurrent(target), AccessibilityPermissionManager.isTrusted() else { return nil }
        return text
    }
}
