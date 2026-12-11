/// When the home permission banner shows and how dismissing it is remembered. The dismissal record is a display preference;
/// the system grant stays the truth for permissions, and Settings › Voice › Permissions always lists the missing ones,
/// so it remains the way to grant access after the banner is dismissed.
enum DashboardPermissionBanner {
    /// The raw values are the persisted tokens (`AppPreferenceKeys.Dashboard.dismissedPermissionBanner`); do not rename them.
    enum Permission: String, CaseIterable {
        case microphone
        case accessibility
        case screenRecording
    }

    /// Dismissing records the permissions missing at that moment; the banner returns only when a permission outside
    /// that record goes missing. With everything granted it never shows.
    static func isShown(missing: Set<Permission>, dismissed: Set<Permission>) -> Bool {
        !missing.isSubset(of: dismissed)
    }

    /// A permission leaves the record as soon as it is granted, so revoking it later counts as newly missing and is shown again.
    static func reconciledRecord(_ dismissed: Set<Permission>, missing: Set<Permission>) -> Set<Permission> {
        dismissed.intersection(missing)
    }

    /// Comma-separated tokens. Unknown tokens (corrupt, or from another version) are dropped, which counts as that
    /// permission never having been dismissed, so the banner still reminds.
    static func decode(_ stored: String) -> Set<Permission> {
        Set(stored.split(separator: ",").compactMap { Permission(rawValue: String($0)) })
    }

    static func encode(_ permissions: Set<Permission>) -> String {
        Permission.allCases.filter(permissions.contains).map(\.rawValue).joined(separator: ",")
    }
}
