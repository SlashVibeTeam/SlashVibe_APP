import Foundation

enum SettingsChapter: String, CaseIterable, Identifiable {
    case account, billing
    #if DEBUG
    /// A preview with sample data and every control disabled; Debug builds only, until the feature is built.
    case apiKeys
    #endif
    case voice, software, device, buttons, general, about, developer
    var id: String { rawValue }
    /// When Settings is opened from the menu or the avatar menu it lands on "General".
    static let landing: SettingsChapter = .general
    var title: String {
        switch self {
        case .account: CreatorCopy.account
        case .billing: AppCopy.billing
        #if DEBUG
        case .apiKeys: AppCopy.apiKeys
        #endif
        case .voice: CreatorCopy.voice
        case .software: AppCopy.agentsChapter
        case .device: CreatorCopy.device
        case .buttons: AppCopy.buttons
        case .general: CreatorCopy.general
        case .about: CreatorCopy.about
        case .developer: AppCopy.developer
        }
    }
    var icon: String {
        switch self {
        case .account: "V2User"
        case .billing: "V2Card"
        #if DEBUG
        case .apiKeys: "V2Key"
        #endif
        case .voice: "V2Mic"
        case .software: "V2Bot"
        case .device: "V2Monitor"
        case .buttons: "V2Gamepad"
        case .general: "V2Sliders"
        case .about: "V2Info"
        case .developer: "V2Chip"
        }
    }
}
