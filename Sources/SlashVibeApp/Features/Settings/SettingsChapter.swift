import Foundation

enum SettingsChapter: String, CaseIterable, Identifiable {
    case account, billing, voice, software, device, buttons, general, about, developer
    var id: String { rawValue }
    /// When Settings is opened from the menu or the avatar menu it lands on "General".
    static let landing: SettingsChapter = .general
    var title: String {
        switch self {
        case .account: CreatorCopy.account
        case .billing: AppCopy.billing
        case .voice: CreatorCopy.voice
        case .software: AppCopy.agentsChapter
        case .device: CreatorCopy.device
        case .buttons: AppCopy.buttons
        case .general: CreatorCopy.general
        case .about: CreatorCopy.about
        case .developer: AppCopy.developer
        }
    }
    /// The line under the chapter's title.
    var subtitle: String {
        switch self {
        case .account: AppCopy.accountSubtitle
        case .billing: AppCopy.billingSubtitle
        case .voice: CreatorCopy.voiceHint
        case .software: AppCopy.agentsChapterHint
        case .device: AppCopy.deviceChapterHint
        case .buttons: AppCopy.buttonsSubtitle
        case .general: CreatorCopy.generalHint
        case .about: AppCopy.aboutSubtitle
        case .developer: AppCopy.developerSubtitle
        }
    }
    var icon: String {
        switch self {
        case .account: "V2User"
        case .billing: "V2Card"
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
