import Foundation

/// The text of an install error in logs and in a notice's technical detail. It names files without their directory, which carries
/// the user's account name; the interface reads the full path from the case itself.
extension HookInstaller.InstallError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .providerNotFound: "providerNotFound"
        case .unsupportedConfiguration: "unsupportedConfiguration"
        case .concurrentEdit: "concurrentEdit"
        case .restoreFailed: "restoreFailed"
        case .userDisabledCodexHooks: "userDisabledCodexHooks"
        case .userDisabledManagedCodexHook: "userDisabledManagedCodexHook"
        case .codexHooksUnknown: "codexHooksUnknown"
        case .pluginFileConflict(let names): "pluginFileConflict files=\(names.joined(separator: ","))"
        case .configUnreadable(let path, let reason): "configUnreadable \(Self.detail(path, reason))"
        case .backupFailed(let path, let reason): "backupFailed \(Self.detail(path, reason))"
        case .configUnwritable(let path, let reason): "configUnwritable \(Self.detail(path, reason))"
        }
    }

    private static func detail(_ path: String, _ reason: String) -> String {
        "file=\((path as NSString).lastPathComponent) reason=\(reason)"
    }

    /// The domain and code of a file error and of the errors under it. A file error's own text names the full path.
    static func reason(of error: any Error) -> String {
        var codes: [String] = []
        var next: NSError? = error as NSError
        while let current = next {
            codes.append("\(current.domain) \(current.code)")
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return codes.joined(separator: ", ")
    }
}
