import Foundation
import SlashVibeApplication
import SlashVibeDeviceClient
import SlashVibeDomain
import SlashVibeInfrastructure

/// Composition point for problem reports (docs/modules/App/problem-report.md).
@MainActor
enum ProblemReportComposition {
    /// Returns the factory for one dialog's model, or nil in a build without problem reports. Either way the time log
    /// collection started is recorded, so a later build that offers reports reads nothing logged before this one.
    static func make(
        authenticatedSession: AuthenticatedURLSession,
        screen: ScreenCoordinator
    ) -> (@MainActor () -> ProblemReportModel)? {
        let collectingSince = logCollectionStart(in: AppPreferenceStore.current, now: Date())
        guard BackendEndpointConfiguration.problemReportEnabled else { return nil }
        let logSource = SystemProblemReportLogSource(
            processNames: [ProcessInfo.processInfo.processName, DeviceRuntimeHelperSupervisor.helperName],
            collectingSince: collectingSince)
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

    /// The first launch of a build that keeps its log free of user content. A missing or unreadable value, or one
    /// ahead of the clock, starts over from now: reading less is safe, reading earlier is not.
    static func logCollectionStart(in defaults: UserDefaults, now: Date) -> Date {
        let key = AppPreferenceKeys.ProblemReport.logCollectionStart
        if let start = defaults.object(forKey: key) as? Date, start <= now { return start }
        defaults.set(now, forKey: key)
        return now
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
