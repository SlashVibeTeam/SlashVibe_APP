import Foundation

/// Attention dot on the update entry (pure function): lit only when an update can run right now.
/// - An app update can always run;
/// - a firmware update installs only with the device connected. While disconnected the badge keeps its owner (the
///   panel keeps the explanation) and the dot stays off.
public enum UpdateEntryAttention {

    public static func isActionable(badge: UpdateBadgeKind?, deviceConnected: Bool) -> Bool {
        switch badge {
        case .app: true
        case .firmware: deviceConnected
        case nil: false
        }
    }
}
