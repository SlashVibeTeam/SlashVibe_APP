import Foundation

/// The page the device is currently on. The detail page carries the task it shows and the snapshot number the user saw at that time; for other pages both are zero.
/// The device reports only when a binding is established or when the page or detail task switches; focus, count and scroll position are not included.
public struct DisplayNavigationState: Sendable, Equatable, Codable {
    public enum Page: UInt8, Sendable, Equatable, Codable {
        case list = 0
        case detail = 1
        case token = 2
        case settings = 3
        case diagnostics = 4

        public var name: String {
            switch self {
            case .list: "list"
            case .detail: "detail"
            case .token: "token"
            case .settings: "settings"
            case .diagnostics: "diagnostics"
            }
        }
    }

    public let page: Page
    public let detailTaskID: UInt64
    public let viewedSnapshotNumber: UInt64

    public init(page: Page, detailTaskID: UInt64 = 0, viewedSnapshotNumber: UInt64 = 0) {
        self.page = page
        self.detailTaskID = detailTaskID
        self.viewedSnapshotNumber = viewedSnapshotNumber
    }
}
