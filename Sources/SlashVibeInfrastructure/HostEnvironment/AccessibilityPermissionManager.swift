import AppKit
@preconcurrency import ApplicationServices
import Foundation

public enum AccessibilityPermissionManager {
    private static let promptRequestedDefaultsKey = InfrastructureStorageKeys.Accessibility.promptRequested
    private static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    public static func isTrusted(prompt: Bool = false) -> Bool {
        if prompt, !AXIsProcessTrusted(), shouldPromptForTrust() {
            let options = [
                kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
            ] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }

        return AXIsProcessTrusted()
    }

    public static func requestTrustIfNeeded() -> Bool {
        isTrusted(prompt: true)
    }

    /// Re-prompts for Accessibility when text delivery needs synthetic input or AX APIs.
    public static func requestTrustForTextDelivery() -> Bool {
        guard AppBundleIdentity.isPackagedApp else {
            return false
        }

        if isTrusted() {
            return true
        }

        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public static func openSystemSettings() {
        if !NSWorkspace.shared.open(settingsURL) {
            SlashVibeLog.log("Could not open Accessibility settings", category: .ui, level: .error)
        }
    }

    /// Electron/Chromium lazy activation: set AXEnhancedUserInterface=true on the target app,
    /// forcing the rendering layer's AX tree to activate (measured: after about 3s the focused element / input text / AX content become readable).
    /// It is not restored after being set; a return of -25208 (NotImplemented) also means it took effect internally, so callers must not treat it as a failure.
    /// Chromium warms up over several seconds. Neither activation nor the current
    /// recording depends on its reply. Keep the synchronous AX write off AppKit.
    private static let activationQueue = DispatchQueue(label: "ai.slashvibe.accessibility.activation", qos: .utility)

    static func requestEnhancedUserInterface(processIdentifier: pid_t) {
        activationQueue.async {
            guard isTrusted() else {
                SlashVibeLog.log("electron AX activation pid=\(processIdentifier) reason=permission_denied", category: .voice)
                return
            }
            let status = enableEnhancedUserInterface(processIdentifier: processIdentifier)
            SlashVibeLog.log("electron AX activation pid=\(processIdentifier) status=\(status.rawValue)", category: .voice)
        }
    }

    private static func enableEnhancedUserInterface(processIdentifier: pid_t) -> AXError {
        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, 0.25)
        return AXUIElementSetAttributeValue(
            applicationElement,
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanTrue
        )
    }

    private static func shouldPromptForTrust(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard !defaults.bool(forKey: promptRequestedDefaultsKey) else {
            return false
        }
        defaults.set(true, forKey: promptRequestedDefaultsKey)
        return true
    }
}
