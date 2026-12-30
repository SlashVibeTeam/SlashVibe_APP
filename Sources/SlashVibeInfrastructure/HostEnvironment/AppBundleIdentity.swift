import Foundation

public enum AppBundleIdentity {
    public static let expectedBundleIdentifier = "ai.slashvibe.desktop"
    public static let supportDirectoryName = "SlashVibe"

    public static var currentBundleIdentifier: String? {
        Bundle.main.bundleIdentifier
    }

    /// True only when running inside the signed `SlashVibe.app` bundle.
    public static var isPackagedApp: Bool {
        currentBundleIdentifier == expectedBundleIdentifier
    }

    /// Stands in for the bundle path in the system log: the path can name the user's folders.
    public static var isInApplications: Bool {
        Bundle.main.bundlePath.hasPrefix("/Applications/")
    }

    public static var launchDiagnostic: String {
        "bundleID=\(currentBundleIdentifier ?? "nil") inApplications=\(isInApplications)"
    }
}
