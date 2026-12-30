import Foundation
import SlashVibeApplication
import SlashVibeDeviceClient
import SlashVibeDomain
import SlashVibeInfrastructure

/// Composition point for problem reports (docs/modules/App/problem-report.md).
@MainActor
enum ProblemReportComposition {
    /// Returns the factory for one dialog's model, or nil in a build without problem reports.
    static func make(
        authenticatedSession: AuthenticatedURLSession,
        screen: ScreenCoordinator
    ) -> (@MainActor () -> ProblemReportModel)? {
        guard BackendEndpointConfiguration.problemReportEnabled else { return nil }
        let logSource = SystemProblemReportLogSource(
            processNames: [ProcessInfo.processInfo.processName, DeviceRuntimeHelperSupervisor.helperName])
        let uploader = ProblemReportUploadClient(
            endpoint: BackendEndpointConfiguration.User.problemReportsURL(
                from: BackendEndpointConfiguration.defaultUserOrigin),
            authenticatedSession: authenticatedSession)
        return { [weak screen] in
            ProblemReportModel(
                environment: environment(firmwareVersion: screen?.snapshot.connectionState.reportedFirmwareVersion),
                logSource: logSource,
                uploader: uploader)
        }
    }

    private static func environment(firmwareVersion: String?) -> ProblemReportEnvironment {
        let info = Bundle.main.infoDictionary
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return ProblemReportEnvironment(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "unknown",
            appBuild: info?["CFBundleVersion"] as? String ?? "unknown",
            osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            firmwareVersion: firmwareVersion)
    }
}
