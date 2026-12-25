/// The versions a problem report states about the machine it comes from. The log header and the upload fields are both
/// built from this one value, and each string is cut here to what the backend accepts, so the two cannot differ.
public struct ProblemReportEnvironment: Sendable, Equatable {
    public static let versionLimit = 64

    public let appVersion: String
    public let appBuild: String
    public let osVersion: String
    /// Nil when it cannot be read, for example with no device connected.
    public let firmwareVersion: String?

    public init(appVersion: String, appBuild: String, osVersion: String, firmwareVersion: String?) {
        self.appVersion = Self.bounded(appVersion)
        self.appBuild = Self.bounded(appBuild)
        self.osVersion = Self.bounded(osVersion)
        self.firmwareVersion = firmwareVersion.map(Self.bounded)
    }

    /// One line, at most `versionLimit` characters: a firmware version is whatever the device answered.
    private static func bounded(_ value: String) -> String {
        let line = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        return String(String.UnicodeScalarView(line.unicodeScalars.prefix(versionLimit)))
    }
}
