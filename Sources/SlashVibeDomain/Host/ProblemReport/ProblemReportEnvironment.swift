/// The versions a problem report states about the machine it comes from. The log header and the upload fields are both
/// built from this one value, with each field limited to what the backend accepts.
public struct ProblemReportEnvironment: Sendable, Equatable {
    public static let versionLimit = 64

    public let appVersion: String
    public let appBuild: String
    public let osVersion: String
    /// Only a recognized Screen version can go into the separate, unmasked upload field.
    public let firmwareVersion: String?

    public init(appVersion: String, appBuild: String, osVersion: String, firmwareVersion: String?) {
        self.appVersion = Self.bounded(appVersion)
        self.appBuild = Self.bounded(appBuild)
        self.osVersion = Self.bounded(osVersion)
        self.firmwareVersion = firmwareVersion.flatMap { P4FirmwareVersion(string: $0)?.text }
    }

    /// One line, at most `versionLimit` characters.
    private static func bounded(_ value: String) -> String {
        let line = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        return String(String.UnicodeScalarView(line.unicodeScalars.prefix(versionLimit)))
    }
}
