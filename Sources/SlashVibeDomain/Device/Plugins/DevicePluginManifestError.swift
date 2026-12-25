import Foundation

/// Classification of plugin manifest read failures. A single plugin failure only drops that plugin and does not drag down the others in the scan result
/// (ADR 0007 decision 5: onboarding bar = one folder + one manifest + one executable entry,
/// a bad plugin is reported as an independent result).
public enum DevicePluginManifestError: Error, Sendable, Equatable {
    case manifestMissing                     // No manifest.json in the plugin directory
    case manifestUnreadable(String)          // Read failed or not a valid JSON object
    case missingField(String)                // Field missing or wrong type
    case invalidField(field: String, reason: String)  // Has a value but violates DevicePluginManifest constraints
}

public extension DevicePluginManifestError {
    /// The case and the manifest field it is about. `reason`, and a config key inside `field`, are the manifest's own text.
    var logLabel: String {
        switch self {
        case .manifestMissing: "manifestMissing"
        case .manifestUnreadable: "manifestUnreadable"
        case .missingField(let field): "missingField \(Self.withoutKey(field))"
        case .invalidField(let field, _): "invalidField \(Self.withoutKey(field))"
        }
    }

    private static func withoutKey(_ field: String) -> String {
        field.replacingOccurrences(of: #"\[.*\]"#, with: "[]", options: .regularExpression)
    }
}
