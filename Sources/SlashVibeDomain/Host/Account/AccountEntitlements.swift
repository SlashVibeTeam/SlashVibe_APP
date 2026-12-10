import Foundation

/// Feature switches the backend configures per SKU (summary `features`, docs/modules/Account/account-api.md
/// "Entitlements"). Only the keys the App knows are listed here; a key the backend adds that the App does not know is
/// kept in ``AccountEntitlements`` and listed in Settings under its raw name.
public enum AccountFeature: String, Sendable, CaseIterable {
    case cloudSync = "cloud_sync"
    case workBrief = "work_brief"
    /// Pro dictation does not consume credits.
    case proDictationFree = "pro_dictation_free"
    /// External access (spending credits from other software).
    case oauthUsable = "oauth_usable"

    /// Whether the App implements this feature yet. Settings marks an unimplemented item in red and only shows the
    /// value the backend sent; once an item is built, change it here only and its display returns to the normal style.
    public var isImplementedInApp: Bool {
        switch self {
        case .cloudSync, .workBrief, .proDictationFree, .oauthUsable: false
        }
    }
}

/// Limits the backend configures per SKU (summary `limits`, account-api.md "Entitlements").
public enum AccountLimit: String, Sendable, CaseIterable {
    case macLimit = "mac_limit"

    /// Whether the App enforces this limit yet (same as ``AccountFeature/isImplementedInApp``).
    public var isImplementedInApp: Bool {
        switch self {
        case .macLimit: false
        }
    }
}

/// The read result of one entitlement. `unknown`: the summary could not be read, or the backend did not send this
/// key or sent the wrong type; gating must not treat it as "not included" or 0.
public enum AccountEntitlement<Value: Sendable & Equatable>: Sendable, Equatable {
    case known(Value)
    case unknown

    public var value: Value? {
        if case .known(let value) = self { return value }
        return nil
    }
}

/// Feature switches and limits: the only source for "is this feature included" and "what is the limit"; callers do
/// not infer them from the plan name.
public struct AccountEntitlements: Sendable, Equatable {
    /// Only keys the backend sent as booleans; a missing key or one of the wrong type is absent here and reads as
    /// `unknown`.
    public let features: [String: Bool]
    /// Only keys the backend sent as integers.
    public let limits: [String: Int]

    public init(features: [String: Bool], limits: [String: Int]) {
        self.features = features
        self.limits = limits
    }

    public func feature(_ feature: AccountFeature) -> AccountEntitlement<Bool> {
        features[feature.rawValue].map { .known($0) } ?? .unknown
    }

    public func limit(_ limit: AccountLimit) -> AccountEntitlement<Int> {
        limits[limit.rawValue].map { .known($0) } ?? .unknown
    }

    /// Feature keys the backend sent that the App does not know, sorted by name.
    public var unrecognizedFeatureKeys: [String] {
        features.keys.filter { AccountFeature(rawValue: $0) == nil }.sorted()
    }

    /// Limit keys the backend sent that the App does not know, sorted by name.
    public var unrecognizedLimitKeys: [String] {
        limits.keys.filter { AccountLimit(rawValue: $0) == nil }.sorted()
    }
}
