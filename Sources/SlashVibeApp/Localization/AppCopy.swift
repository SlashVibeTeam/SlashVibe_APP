import Foundation

/// Main-window UI copy (table `AppUI`). Maintained by hand: change keys, Chinese/English text and call sites together; do not leave keys without call sites.
enum AppCopy {
    static var aboutCommunity: String { L10n.string("aboutCommunity", table: "AppUI") }
    static var aboutEmailSupport: String { L10n.string("aboutEmailSupport", table: "AppUI") }
    static var aboutSubtitle: String { L10n.string("aboutSubtitle", table: "AppUI") }
    static var aboutUpdates: String { L10n.string("aboutUpdates", table: "AppUI") }
    static var aboutVersion: String { L10n.string("aboutVersion", table: "AppUI") }
    static var accountActionUnavailable: String { L10n.string("accountActionUnavailable", table: "AppUI") }
    static var accountLoading: String { L10n.string("accountLoading", table: "AppUI") }
    static var accountMalformed: String { L10n.string("accountMalformed", table: "AppUI") }
    static var accountManagement: String { L10n.string("accountManagement", table: "AppUI") }
    static var accountMenu: String { L10n.string("accountMenu", table: "AppUI") }
    static var accountOffline: String { L10n.string("accountOffline", table: "AppUI") }
    static var accountSignInToView: String { L10n.string("accountSignInToView", table: "AppUI") }
    static var accountSubtitle: String { L10n.string("accountSubtitle", table: "AppUI") }
    static var accountUnavailable: String { L10n.string("accountUnavailable", table: "AppUI") }
    static var addKey: String { L10n.string("addKey", table: "AppUI") }
    static var addressCity: String { L10n.string("addressCity", table: "AppUI") }
    static var addressCountry: String { L10n.string("addressCountry", table: "AppUI") }
    static var addressCountryInvalid: String { L10n.string("addressCountryInvalid", table: "AppUI") }
    static var addressLine1: String { L10n.string("addressLine1", table: "AppUI") }
    static var addressLine2: String { L10n.string("addressLine2", table: "AppUI") }
    static var addressPostalCode: String { L10n.string("addressPostalCode", table: "AppUI") }
    static var addressSave: String { L10n.string("addressSave", table: "AppUI") }
    static var addressSaved: String { L10n.string("addressSaved", table: "AppUI") }
    static var addressState: String { L10n.string("addressState", table: "AppUI") }
    static var addWord: String { L10n.string("addWord", table: "AppUI") }
    static func addedByYouCount(_ a0: Int) -> String { L10n.string("addedByYouCount", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static func agentConnected(_ a0: Int) -> String { L10n.string("agentConnected", table: "AppUI", arguments: [a0]) }
    static var agentIslandDebug: String { L10n.string("agentIslandDebug", table: "AppUI") }
    static var agentIslandDebugHint: String { L10n.string("agentIslandDebugHint", table: "AppUI") }
    static var agentConsentConnect: String { L10n.string("agentConsentConnect", table: "AppUI") }
    static var agentConsentHint: String { L10n.string("agentConsentHint", table: "AppUI") }
    static var agentConsentLater: String { L10n.string("agentConsentLater", table: "AppUI") }
    static var agentConsentTitle: String { L10n.string("agentConsentTitle", table: "AppUI") }
    static var agentNotDetected: String { L10n.string("agentNotDetected", table: "AppUI") }
    static var agentsChapter: String { L10n.string("agentsChapter", table: "AppUI") }
    static var agentsChapterHint: String { L10n.string("agentsChapterHint", table: "AppUI") }
    static var agentsGroup: String { L10n.string("agentsGroup", table: "AppUI") }
    static var aiWriting: String { L10n.string("aiWriting", table: "AppUI") }
    static var allTab: String { L10n.string("allTab", table: "AppUI") }
    static var apiKeys: String { L10n.string("apiKeys", table: "AppUI") }
    static var apiKeysSubtitle: String { L10n.string("apiKeysSubtitle", table: "AppUI") }
    static var appearance: String { L10n.string("appearance", table: "AppUI") }
    static var appearanceDark: String { L10n.string("appearanceDark", table: "AppUI") }
    static var appearanceLight: String { L10n.string("appearanceLight", table: "AppUI") }
    static var appsSignedIn: String { L10n.string("appsSignedIn", table: "AppUI") }
    static func appVersion(_ a0: String) -> String { L10n.string("appVersion", table: "AppUI", arguments: [a0]) }
    static func autoAddedCount(_ a0: Int) -> String { L10n.string("autoAddedCount", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var billing: String { L10n.string("billing", table: "AppUI") }
    static var billingAddress: String { L10n.string("billingAddress", table: "AppUI") }
    static var billingAddressAdd: String { L10n.string("billingAddressAdd", table: "AppUI") }
    static var billingAddressEdit: String { L10n.string("billingAddressEdit", table: "AppUI") }
    static func billingAddressHint(_ a0: String) -> String { L10n.string("billingAddressHint", table: "AppUI", arguments: [a0]) }
    static var billingAddressNone: String { L10n.string("billingAddressNone", table: "AppUI") }
    static var billingAddressSubtitle: String { L10n.string("billingAddressSubtitle", table: "AppUI") }
    static var billingAddressUnknown: String { L10n.string("billingAddressUnknown", table: "AppUI") }
    static var billingSubtitle: String { L10n.string("billingSubtitle", table: "AppUI") }
    static var buttons: String { L10n.string("buttons", table: "AppUI") }
    static var buttonsSubtitle: String { L10n.string("buttonsSubtitle", table: "AppUI") }
    static var cancelRenewal: String { L10n.string("cancelRenewal", table: "AppUI") }
    static var cardChangeTitle: String { L10n.string("cardChangeTitle", table: "AppUI") }
    static var cardChargeFailed: String { L10n.string("cardChargeFailed", table: "AppUI") }
    static func cardCurrentCard(_ a0: String) -> String { L10n.string("cardCurrentCard", table: "AppUI", arguments: [a0]) }
    static var cardFootnoteRecover: String { L10n.string("cardFootnoteRecover", table: "AppUI") }
    static var cardFootnoteReplace: String { L10n.string("cardFootnoteReplace", table: "AppUI") }
    static var cardNewTitle: String { L10n.string("cardNewTitle", table: "AppUI") }
    static func cardNextCharge(_ a0: String) -> String { L10n.string("cardNextCharge", table: "AppUI", arguments: [a0]) }
    static var cardNoCardYet: String { L10n.string("cardNoCardYet", table: "AppUI") }
    static var cardNoChargeToday: String { L10n.string("cardNoChargeToday", table: "AppUI") }
    static var cardRecoverDue: String { L10n.string("cardRecoverDue", table: "AppUI") }
    static var cardRecoverOnSave: String { L10n.string("cardRecoverOnSave", table: "AppUI") }
    static var cardRecoverTitle: String { L10n.string("cardRecoverTitle", table: "AppUI") }
    static var cardSave: String { L10n.string("cardSave", table: "AppUI") }
    static var cardSaveAndPay: String { L10n.string("cardSaveAndPay", table: "AppUI") }
    static var changePlan: String { L10n.string("changePlan", table: "AppUI") }
    static var checkoutBackToBilling: String { L10n.string("checkoutBackToBilling", table: "AppUI") }
    static var checkoutBackToPlans: String { L10n.string("checkoutBackToPlans", table: "AppUI") }
    static var checkoutBilledMonthly: String { L10n.string("checkoutBilledMonthly", table: "AppUI") }
    static var checkoutBilledYearly: String { L10n.string("checkoutBilledYearly", table: "AppUI") }
    static var checkoutDueToday: String { L10n.string("checkoutDueToday", table: "AppUI") }
    static var checkoutFootnoteMonthly: String { L10n.string("checkoutFootnoteMonthly", table: "AppUI") }
    static var checkoutFootnoteNoInterval: String { L10n.string("checkoutFootnoteNoInterval", table: "AppUI") }
    static var checkoutFootnoteYearly: String { L10n.string("checkoutFootnoteYearly", table: "AppUI") }
    static var checkoutFormTitle: String { L10n.string("checkoutFormTitle", table: "AppUI") }
    static var checkoutPerMonth: String { L10n.string("checkoutPerMonth", table: "AppUI") }
    static var checkoutPerYear: String { L10n.string("checkoutPerYear", table: "AppUI") }
    static var checkoutPlanMissing: String { L10n.string("checkoutPlanMissing", table: "AppUI") }
    static var checkoutSubmit: String { L10n.string("checkoutSubmit", table: "AppUI") }
    static func checkoutSubscribeTo(_ a0: String) -> String { L10n.string("checkoutSubscribeTo", table: "AppUI", arguments: [a0]) }
    static var checkoutTax: String { L10n.string("checkoutTax", table: "AppUI") }
    static func checkoutTaxNamed(_ a0: String) -> String { L10n.string("checkoutTaxNamed", table: "AppUI", arguments: [a0]) }
    static var checkoutTaxPending: String { L10n.string("checkoutTaxPending", table: "AppUI") }
    static var cloudAIPaused: String { L10n.string("cloudAIPaused", table: "AppUI") }
    static var connectionHelp: String { L10n.string("connectionHelp", table: "AppUI") }
    static var credits: String { L10n.string("credits", table: "AppUI") }
    static func creditsFraction(_ a0: Int, _ a1: Int) -> String { L10n.string("creditsFraction", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale)), a1.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static func creditsLeft(_ a0: Int, _ a1: Int) -> String { L10n.string("creditsLeft", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale)), a1.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var creditsThisPeriod: String { L10n.string("creditsThisPeriod", table: "AppUI") }
    static func creditsUsedOf(_ a0: Int, _ a1: Int) -> String { L10n.string("creditsUsedOf", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale)), a1.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var dashboardDisconnected: String { L10n.string("dashboardDisconnected", table: "AppUI") }
    static var dashboardSimulatedDevice: String { L10n.string("dashboardSimulatedDevice", table: "AppUI") }
    static var devButtonsGroup: String { L10n.string("devButtonsGroup", table: "AppUI") }
    static var devOpenInButtons: String { L10n.string("devOpenInButtons", table: "AppUI") }
    static var devPerAppRules: String { L10n.string("devPerAppRules", table: "AppUI") }
    static var devPerAppRulesHint: String { L10n.string("devPerAppRulesHint", table: "AppUI") }
    static var developer: String { L10n.string("developer", table: "AppUI") }
    static var developerMode: String { L10n.string("developerMode", table: "AppUI") }
    static var developerModeHint: String { L10n.string("developerModeHint", table: "AppUI") }
    static var developerSubtitle: String { L10n.string("developerSubtitle", table: "AppUI") }
    static var deviceChapterHint: String { L10n.string("deviceChapterHint", table: "AppUI") }
    static var deviceHelpGroup: String { L10n.string("deviceHelpGroup", table: "AppUI") }
    static var deviceHelpStep1: String { L10n.string("deviceHelpStep1", table: "AppUI") }
    static var deviceHelpStep2: String { L10n.string("deviceHelpStep2", table: "AppUI") }
    static var deviceHelpStep3: String { L10n.string("deviceHelpStep3", table: "AppUI") }
    static var deviceMicrophone: String { L10n.string("deviceMicrophone", table: "AppUI") }
    static var deviceScreenSound: String { L10n.string("deviceScreenSound", table: "AppUI") }
    static var deviceSessionsGroup: String { L10n.string("deviceSessionsGroup", table: "AppUI") }
    static var deviceTrouble1: String { L10n.string("deviceTrouble1", table: "AppUI") }
    static var deviceTrouble2: String { L10n.string("deviceTrouble2", table: "AppUI") }
    static var deviceTrouble3: String { L10n.string("deviceTrouble3", table: "AppUI") }
    static var deviceTroubleGroup: String { L10n.string("deviceTroubleGroup", table: "AppUI") }
    static var deviceUnsaved: String { L10n.string("deviceUnsaved", table: "AppUI") }
    static var deviceWindowDebug: String { L10n.string("deviceWindowDebug", table: "AppUI") }
    static var deviceWindowDebugHint: String { L10n.string("deviceWindowDebugHint", table: "AppUI") }
    static var deviceWindowDown: String { L10n.string("deviceWindowDown", table: "AppUI") }
    static var deviceWindowHide: String { L10n.string("deviceWindowHide", table: "AppUI") }
    static var deviceWindowSize: String { L10n.string("deviceWindowSize", table: "AppUI") }
    static var deviceWindowKey1: String { L10n.string("deviceWindowKey1", table: "AppUI") }
    static var deviceWindowKey2: String { L10n.string("deviceWindowKey2", table: "AppUI") }
    static var deviceWindowKey3: String { L10n.string("deviceWindowKey3", table: "AppUI") }
    static var deviceWindowKey4: String { L10n.string("deviceWindowKey4", table: "AppUI") }
    static var deviceWindowKeyboardHint: String { L10n.string("deviceWindowKeyboardHint", table: "AppUI") }
    static var deviceWindowLeft: String { L10n.string("deviceWindowLeft", table: "AppUI") }
    static var deviceWindowAudioNotSelected: String { L10n.string("deviceWindowAudioNotSelected", table: "AppUI") }
    static var deviceWindowMenu: String { L10n.string("deviceWindowMenu", table: "AppUI") }
    static var deviceWindowMicrophone: String { L10n.string("deviceWindowMicrophone", table: "AppUI") }
    static var deviceWindowSpeaker: String { L10n.string("deviceWindowSpeaker", table: "AppUI") }
    static var deviceWindowRight: String { L10n.string("deviceWindowRight", table: "AppUI") }
    static var deviceWindowSourceBuiltIn: String { L10n.string("deviceWindowSourceBuiltIn", table: "AppUI") }
    static var deviceWindowSourcePlugin: String { L10n.string("deviceWindowSourcePlugin", table: "AppUI") }
    static var deviceWindowTitle: String { L10n.string("deviceWindowTitle", table: "AppUI") }
    static var deviceWindowUp: String { L10n.string("deviceWindowUp", table: "AppUI") }
    static var deviceWindowWaiting: String { L10n.string("deviceWindowWaiting", table: "AppUI") }
    static var dictation: String { L10n.string("dictation", table: "AppUI") }
    static var dictionaryEmptyBody: String { L10n.string("dictionaryEmptyBody", table: "AppUI") }
    static var dictionaryEmptyTitle: String { L10n.string("dictionaryEmptyTitle", table: "AppUI") }
    static var dictionaryLearnedEmptyHint: String { L10n.string("dictionaryLearnedEmptyHint", table: "AppUI") }
    static var dictionaryLearnedEmptyOff: String { L10n.string("dictionaryLearnedEmptyOff", table: "AppUI") }
    static var dictionaryLearnedEmptyTitle: String { L10n.string("dictionaryLearnedEmptyTitle", table: "AppUI") }
    static var disconnect: String { L10n.string("disconnect", table: "AppUI") }
    static var doublePress: String { L10n.string("doublePress", table: "AppUI") }
    static func downloadReceipt(_ a0: String) -> String { L10n.string("downloadReceipt", table: "AppUI", arguments: [a0]) }
    static var entitlementCloudSync: String { L10n.string("entitlementCloudSync", table: "AppUI") }
    static var entitlementDictationFree: String { L10n.string("entitlementDictationFree", table: "AppUI") }
    static var entitlementMacLimit: String { L10n.string("entitlementMacLimit", table: "AppUI") }
    static func entitlementMacLimitValue(_ a0: Int) -> String { L10n.string("entitlementMacLimitValue", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var entitlementNotInApp: String { L10n.string("entitlementNotInApp", table: "AppUI") }
    static var entitlementOff: String { L10n.string("entitlementOff", table: "AppUI") }
    static var entitlementOn: String { L10n.string("entitlementOn", table: "AppUI") }
    static var entitlementOtherApps: String { L10n.string("entitlementOtherApps", table: "AppUI") }
    static var entitlementsGroup: String { L10n.string("entitlementsGroup", table: "AppUI") }
    static var entitlementWorkBrief: String { L10n.string("entitlementWorkBrief", table: "AppUI") }
    static func expires(_ a0: String) -> String { L10n.string("expires", table: "AppUI", arguments: [a0]) }
    static var features: String { L10n.string("features", table: "AppUI") }
    static var firmwareConnectToUpdate: String { L10n.string("firmwareConnectToUpdate", table: "AppUI") }
    static var firmwareNeedsDevice: String { L10n.string("firmwareNeedsDevice", table: "AppUI") }
    static var firmwarePreviewOnDeviceWindow: String { L10n.string("firmwarePreviewOnDeviceWindow", table: "AppUI") }
    static var firmwarePreviewMissingHint: String { L10n.string("firmwarePreviewMissingHint", table: "AppUI") }
    static var firmwarePreviewUnavailable: String { L10n.string("firmwarePreviewUnavailable", table: "AppUI") }
    static var grokBotHint: String { L10n.string("grokBotHint", table: "AppUI") }
    static var help: String { L10n.string("help", table: "AppUI") }
    static var helpGroup: String { L10n.string("helpGroup", table: "AppUI") }
    static var hold: String { L10n.string("hold", table: "AppUI") }
    static var interfaceGroup: String { L10n.string("interfaceGroup", table: "AppUI") }
    static var islandAnswerPlaceholder: String { L10n.string("islandAnswerPlaceholder", table: "AppUI") }
    static func islandAnswered(_ a0: Int, _ a1: Int) -> String { L10n.string("islandAnswered", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale)), a1.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static func islandApprovalsNeedYou(_ a0: Int) -> String { L10n.string("islandApprovalsNeedYou", table: "AppUI", arguments: [a0]) }
    static var islandApprove: String { L10n.string("islandApprove", table: "AppUI") }
    static var islandApproveAll: String { L10n.string("islandApproveAll", table: "AppUI") }
    static var islandApproveSession: String { L10n.string("islandApproveSession", table: "AppUI") }
    static var islandContinueInWindow: String { L10n.string("islandContinueInWindow", table: "AppUI") }
    static var islandDeny: String { L10n.string("islandDeny", table: "AppUI") }
    static var islandDone: String { L10n.string("islandDone", table: "AppUI") }
    static var islandFinishVerification: String { L10n.string("islandFinishVerification", table: "AppUI") }
    static var islandHandleInHost: String { L10n.string("islandHandleInHost", table: "AppUI") }
    static var islandJumpFailed: String { L10n.string("islandJumpFailed", table: "AppUI") }
    static func islandJumpTo(_ a0: String) -> String { L10n.string("islandJumpTo", table: "AppUI", arguments: [a0]) }
    static var islandJumpUnavailable: String { L10n.string("islandJumpUnavailable", table: "AppUI") }
    static var islandModeAuto: String { L10n.string("islandModeAuto", table: "AppUI") }
    static var islandModeAutoAsk: String { L10n.string("islandModeAutoAsk", table: "AppUI") }
    static var islandNoSessions: String { L10n.string("islandNoSessions", table: "AppUI") }
    static var islandPlan: String { L10n.string("islandPlan", table: "AppUI") }
    static var islandPlanUnavailable: String { L10n.string("islandPlanUnavailable", table: "AppUI") }
    static var islandQuestion: String { L10n.string("islandQuestion", table: "AppUI") }
    static var islandResize: String { L10n.string("islandResize", table: "AppUI") }
    static var islandSend: String { L10n.string("islandSend", table: "AppUI") }
    static var islandSessionGone: String { L10n.string("islandSessionGone", table: "AppUI") }
    static var islandSkip: String { L10n.string("islandSkip", table: "AppUI") }
    static var islandStatusAnswer: String { L10n.string("islandStatusAnswer", table: "AppUI") }
    static var islandStatusFailed: String { L10n.string("islandStatusFailed", table: "AppUI") }
    static var islandStatusIdle: String { L10n.string("islandStatusIdle", table: "AppUI") }
    static var islandStatusReady: String { L10n.string("islandStatusReady", table: "AppUI") }
    static var islandStatusWorking: String { L10n.string("islandStatusWorking", table: "AppUI") }
    static func islandSubagentsWorking(_ a0: Int) -> String { L10n.string("islandSubagentsWorking", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var islandTasks: String { L10n.string("islandTasks", table: "AppUI") }
    static func islandToolsActive(_ a0: Int) -> String { L10n.string("islandToolsActive", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var islandTurnFailed: String { L10n.string("islandTurnFailed", table: "AppUI") }
    static var islandTypeAnswer: String { L10n.string("islandTypeAnswer", table: "AppUI") }
    static var islandUserAction: String { L10n.string("islandUserAction", table: "AppUI") }
    static var islandWorking: String { L10n.string("islandWorking", table: "AppUI") }
    static func islandWorkingTool(_ a0: String) -> String { L10n.string("islandWorkingTool", table: "AppUI", arguments: [a0]) }
    static func islandYou(_ a0: String) -> String { L10n.string("islandYou", table: "AppUI", arguments: [a0]) }
    static var keyOldLaptop: String { L10n.string("keyOldLaptop", table: "AppUI") }
    static var keyPersonal: String { L10n.string("keyPersonal", table: "AppUI") }
    static var keyRejected: String { L10n.string("keyRejected", table: "AppUI") }
    static var keyWork: String { L10n.string("keyWork", table: "AppUI") }
    static func kmAccessibilityBody(_ a0: String) -> String { L10n.string("kmAccessibilityBody", table: "AppUI", arguments: [a0]) }
    static var kmAccessibilityHead: String { L10n.string("kmAccessibilityHead", table: "AppUI") }
    static func kmAgentGuide(_ a0: String) -> String { L10n.string("kmAgentGuide", table: "AppUI", arguments: [a0]) }
    static var kmAllApps: String { L10n.string("kmAllApps", table: "AppUI") }
    static var kmBrokenHead: String { L10n.string("kmBrokenHead", table: "AppUI") }
    static var kmBrokenShape: String { L10n.string("kmBrokenShape", table: "AppUI") }
    static func kmBrokenVersion(_ a0: Int) -> String { L10n.string("kmBrokenVersion", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var kmCancel: String { L10n.string("kmCancel", table: "AppUI") }
    static var kmChooseApp: String { L10n.string("kmChooseApp", table: "AppUI") }
    static func kmComboHint(_ a0: String) -> String { L10n.string("kmComboHint", table: "AppUI", arguments: [a0]) }
    static func kmComboTitle(_ a0: String, _ a1: String) -> String { L10n.string("kmComboTitle", table: "AppUI", arguments: [a0, a1]) }
    static var kmCombosHead: String { L10n.string("kmCombosHead", table: "AppUI") }
    static var kmCombosHint: String { L10n.string("kmCombosHint", table: "AppUI") }
    static var kmConfirm: String { L10n.string("kmConfirm", table: "AppUI") }
    static var kmCopied: String { L10n.string("kmCopied", table: "AppUI") }
    static var kmCopyForAgent: String { L10n.string("kmCopyForAgent", table: "AppUI") }
    static var kmDelay: String { L10n.string("kmDelay", table: "AppUI") }
    static var kmDelayTalk: String { L10n.string("kmDelayTalk", table: "AppUI") }
    static var kmDeviceActions: String { L10n.string("kmDeviceActions", table: "AppUI") }
    static var kmExport: String { L10n.string("kmExport", table: "AppUI") }
    static var kmFileDefault: String { L10n.string("kmFileDefault", table: "AppUI") }
    static var kmFileHead: String { L10n.string("kmFileHead", table: "AppUI") }
    static func kmFileSummary(_ a0: Int, _ a1: Int, _ a2: Int) -> String { L10n.string("kmFileSummary", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale)), a1.formatted(.number.locale(AppLocale.resolutionLocale)), a2.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var kmFooter: String { L10n.string("kmFooter", table: "AppUI") }
    static var kmHoldOnly: String { L10n.string("kmHoldOnly", table: "AppUI") }
    static var kmImport: String { L10n.string("kmImport", table: "AppUI") }
    static var kmImportConfirm: String { L10n.string("kmImportConfirm", table: "AppUI") }
    static var kmImportConfirmScripts: String { L10n.string("kmImportConfirmScripts", table: "AppUI") }
    static func kmImportCounts(_ a0: Int, _ a1: Int, _ a2: Int) -> String { L10n.string("kmImportCounts", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale)), a1.formatted(.number.locale(AppLocale.resolutionLocale)), a2.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static func kmImportFailed(_ a0: String) -> String { L10n.string("kmImportFailed", table: "AppUI", arguments: [a0]) }
    static var kmImportReplaces: String { L10n.string("kmImportReplaces", table: "AppUI") }
    static var kmImportScriptsHead: String { L10n.string("kmImportScriptsHead", table: "AppUI") }
    static func kmImportSkipped(_ a0: Int) -> String { L10n.string("kmImportSkipped", table: "AppUI", arguments: [a0]) }
    static var kmImportTitle: String { L10n.string("kmImportTitle", table: "AppUI") }
    static var kmIssueApp: String { L10n.string("kmIssueApp", table: "AppUI") }
    static func kmIssueComboModifier(_ a0: String) -> String { L10n.string("kmIssueComboModifier", table: "AppUI", arguments: [a0]) }
    static var kmIssueComboSameKey: String { L10n.string("kmIssueComboSameKey", table: "AppUI") }
    static func kmIssueEmpty(_ a0: String) -> String { L10n.string("kmIssueEmpty", table: "AppUI", arguments: [a0]) }
    static func kmIssueFirmwareKey(_ a0: String) -> String { L10n.string("kmIssueFirmwareKey", table: "AppUI", arguments: [a0]) }
    static var kmIssueHoldOnly: String { L10n.string("kmIssueHoldOnly", table: "AppUI") }
    static var kmIssueMissingAction: String { L10n.string("kmIssueMissingAction", table: "AppUI") }
    static var kmIssueMissingKey: String { L10n.string("kmIssueMissingKey", table: "AppUI") }
    static var kmIssueNotObject: String { L10n.string("kmIssueNotObject", table: "AppUI") }
    static func kmIssueOverridden(_ a0: Int) -> String { L10n.string("kmIssueOverridden", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var kmIssueScriptTooLong: String { L10n.string("kmIssueScriptTooLong", table: "AppUI") }
    static func kmIssueShortcut(_ a0: String) -> String { L10n.string("kmIssueShortcut", table: "AppUI", arguments: [a0]) }
    static func kmIssueURL(_ a0: String) -> String { L10n.string("kmIssueURL", table: "AppUI", arguments: [a0]) }
    static func kmIssueUnknownAction(_ a0: String) -> String { L10n.string("kmIssueUnknownAction", table: "AppUI", arguments: [a0]) }
    static func kmIssueUnknownKey(_ a0: String) -> String { L10n.string("kmIssueUnknownKey", table: "AppUI", arguments: [a0]) }
    static func kmIssueUnknownPress(_ a0: String) -> String { L10n.string("kmIssueUnknownPress", table: "AppUI", arguments: [a0]) }
    static func kmIssueUnknownStep(_ a0: String) -> String { L10n.string("kmIssueUnknownStep", table: "AppUI", arguments: [a0]) }
    static var kmIssueWait: String { L10n.string("kmIssueWait", table: "AppUI") }
    static var kmMapKey: String { L10n.string("kmMapKey", table: "AppUI") }
    static var kmModifier: String { L10n.string("kmModifier", table: "AppUI") }
    static var kmMore: String { L10n.string("kmMore", table: "AppUI") }
    static func kmMoveNoSlot(_ a0: String) -> String { L10n.string("kmMoveNoSlot", table: "AppUI", arguments: [a0]) }
    static func kmMoveNotice(_ a0: String, _ a1: String) -> String { L10n.string("kmMoveNotice", table: "AppUI", arguments: [a0, a1]) }
    static func kmMoved(_ a0: String, _ a1: String) -> String { L10n.string("kmMoved", table: "AppUI", arguments: [a0, a1]) }
    static var kmNextWindow: String { L10n.string("kmNextWindow", table: "AppUI") }
    static func kmNoKey(_ a0: String) -> String { L10n.string("kmNoKey", table: "AppUI", arguments: [a0]) }
    static var kmNone: String { L10n.string("kmNone", table: "AppUI") }
    static var kmPrevWindow: String { L10n.string("kmPrevWindow", table: "AppUI") }
    static var kmRecordHint: String { L10n.string("kmRecordHint", table: "AppUI") }
    static var kmRecordTitle: String { L10n.string("kmRecordTitle", table: "AppUI") }
    static var kmRecordUnsupported: String { L10n.string("kmRecordUnsupported", table: "AppUI") }
    static var kmRecordWaiting: String { L10n.string("kmRecordWaiting", table: "AppUI") }
    static func kmRemoveApp(_ a0: String) -> String { L10n.string("kmRemoveApp", table: "AppUI", arguments: [a0]) }
    static var kmRemoveMapping: String { L10n.string("kmRemoveMapping", table: "AppUI") }
    static func kmRestoreCell(_ a0: String) -> String { L10n.string("kmRestoreCell", table: "AppUI", arguments: [a0]) }
    static var kmReveal: String { L10n.string("kmReveal", table: "AppUI") }
    static func kmRuleLine(_ a0: Int, _ a1: String) -> String { L10n.string("kmRuleLine", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale)), a1]) }
    static var kmSameAsAllApps: String { L10n.string("kmSameAsAllApps", table: "AppUI") }
    static var kmSave: String { L10n.string("kmSave", table: "AppUI") }
    static var kmSay: String { L10n.string("kmSay", table: "AppUI") }
    static var kmScopeLabel: String { L10n.string("kmScopeLabel", table: "AppUI") }
    static var kmScreenHintsDefault: String { L10n.string("kmScreenHintsDefault", table: "AppUI") }
    static func kmScriptDialogTitle(_ a0: String) -> String { L10n.string("kmScriptDialogTitle", table: "AppUI", arguments: [a0]) }
    static var kmScriptHint: String { L10n.string("kmScriptHint", table: "AppUI") }
    static var kmScriptItem: String { L10n.string("kmScriptItem", table: "AppUI") }
    static var kmScriptReviewHint: String { L10n.string("kmScriptReviewHint", table: "AppUI") }
    static func kmScriptValue(_ a0: String) -> String { L10n.string("kmScriptValue", table: "AppUI", arguments: [a0]) }
    static func kmSkippedHead(_ a0: Int) -> String { L10n.string("kmSkippedHead", table: "AppUI", arguments: [a0]) }
    static func kmStepsValue(_ a0: Int) -> String { L10n.string("kmStepsValue", table: "AppUI", arguments: [a0]) }
    static var kmTalkHold: String { L10n.string("kmTalkHold", table: "AppUI") }
    static var kmTalkToggle: String { L10n.string("kmTalkToggle", table: "AppUI") }
    static func kmTapOnRelease(_ a0: String) -> String { L10n.string("kmTapOnRelease", table: "AppUI", arguments: [a0]) }
    static var kmUndo: String { L10n.string("kmUndo", table: "AppUI") }
    static var launchAtLogin: String { L10n.string("launchAtLogin", table: "AppUI") }
    static var launchAtLoginApproval: String { L10n.string("launchAtLoginApproval", table: "AppUI") }
    static var launchAtLoginFailed: String { L10n.string("launchAtLoginFailed", table: "AppUI") }
    static func learnedWords(_ a0: String) -> String { L10n.string("learnedWords", table: "AppUI", arguments: [a0]) }
    static var legalGroup: String { L10n.string("legalGroup", table: "AppUI") }
    static func listJoinAnd(_ a0: String, _ a1: String) -> String { L10n.string("listJoinAnd", table: "AppUI", arguments: [a0, a1]) }
    static var listSeparator: String { L10n.string("listSeparator", table: "AppUI") }
    static var liteAndPro: String { L10n.string("liteAndPro", table: "AppUI") }
    static var managePlugins: String { L10n.string("managePlugins", table: "AppUI") }
    static var mockKeysNotice: String { L10n.string("mockKeysNotice", table: "AppUI") }
    static var noCreditsLeft: String { L10n.string("noCreditsLeft", table: "AppUI") }
    static var notUsed: String { L10n.string("notUsed", table: "AppUI") }
    static var noUpdates: String { L10n.string("noUpdates", table: "AppUI") }
    static var onboardingGuide: String { L10n.string("onboardingGuide", table: "AppUI") }
    static var openLink: String { L10n.string("openLink", table: "AppUI") }
    static var openSlashVibe: String { L10n.string("openSlashVibe", table: "AppUI") }
    static var orderingFreshness: String { L10n.string("orderingFreshness", table: "AppUI") }
    static var orderingFreshnessDetail: String { L10n.string("orderingFreshnessDetail", table: "AppUI") }
    static var orderingNeedsYouFirst: String { L10n.string("orderingNeedsYouFirst", table: "AppUI") }
    static var orderingNeedsYouFirstDetail: String { L10n.string("orderingNeedsYouFirstDetail", table: "AppUI") }
    static var orderingNewestResponse: String { L10n.string("orderingNewestResponse", table: "AppUI") }
    static var orderingNewestResponseDetail: String { L10n.string("orderingNewestResponseDetail", table: "AppUI") }
    static var ownKeyNoCredits: String { L10n.string("ownKeyNoCredits", table: "AppUI") }
    static var paidCreditsUsedUp: String { L10n.string("paidCreditsUsedUp", table: "AppUI") }
    static var payment: String { L10n.string("payment", table: "AppUI") }
    static var paymentActivating: String { L10n.string("paymentActivating", table: "AppUI") }
    static var paymentActivationDelayed: String { L10n.string("paymentActivationDelayed", table: "AppUI") }
    static var paymentAddCard: String { L10n.string("paymentAddCard", table: "AppUI") }
    static var paymentAlreadySubscribed: String { L10n.string("paymentAlreadySubscribed", table: "AppUI") }
    static var paymentCardUnknown: String { L10n.string("paymentCardUnknown", table: "AppUI") }
    static var paymentCardUpdated: String { L10n.string("paymentCardUpdated", table: "AppUI") }
    static var paymentCardUpdatedResultUnknown: String { L10n.string("paymentCardUpdatedResultUnknown", table: "AppUI") }
    static var paymentCardUpdatedRetryFailed: String { L10n.string("paymentCardUpdatedRetryFailed", table: "AppUI") }
    static var paymentChangeCard: String { L10n.string("paymentChangeCard", table: "AppUI") }
    static var paymentConfirming: String { L10n.string("paymentConfirming", table: "AppUI") }
    static func paymentFailedCoveredGift(_ a0: String) -> String { L10n.string("paymentFailedCoveredGift", table: "AppUI", arguments: [a0]) }
    static func paymentFailedCoveredManual(_ a0: String) -> String { L10n.string("paymentFailedCoveredManual", table: "AppUI", arguments: [a0]) }
    static func paymentFailedCoveredOther(_ a0: String) -> String { L10n.string("paymentFailedCoveredOther", table: "AppUI", arguments: [a0]) }
    static var paymentFailedHint: String { L10n.string("paymentFailedHint", table: "AppUI") }
    static func paymentFailedNote(_ a0: String, _ a1: String) -> String { L10n.string("paymentFailedNote", table: "AppUI", arguments: [a0, a1]) }
    static var paymentFailedTitle: String { L10n.string("paymentFailedTitle", table: "AppUI") }
    static func paymentFormFailed(_ a0: String) -> String { L10n.string("paymentFormFailed", table: "AppUI", arguments: [a0]) }
    static var paymentNotConfigured: String { L10n.string("paymentNotConfigured", table: "AppUI") }
    static var paymentNothingToRetry: String { L10n.string("paymentNothingToRetry", table: "AppUI") }
    static var paymentPastDue: String { L10n.string("paymentPastDue", table: "AppUI") }
    static var paymentPlanChanged: String { L10n.string("paymentPlanChanged", table: "AppUI") }
    static var paymentRequestRejected: String { L10n.string("paymentRequestRejected", table: "AppUI") }
    static var paymentResultUnknown: String { L10n.string("paymentResultUnknown", table: "AppUI") }
    static var paymentRetry: String { L10n.string("paymentRetry", table: "AppUI") }
    static func paymentRetryHint(_ a0: String) -> String { L10n.string("paymentRetryHint", table: "AppUI", arguments: [a0]) }
    static var paymentRetryStillFailed: String { L10n.string("paymentRetryStillFailed", table: "AppUI") }
    static func paymentServerError(_ a0: String) -> String { L10n.string("paymentServerError", table: "AppUI", arguments: [a0]) }
    static var paymentStillUnpaid: String { L10n.string("paymentStillUnpaid", table: "AppUI") }
    static var paymentSucceeded: String { L10n.string("paymentSucceeded", table: "AppUI") }
    static var paymentUpgradeFailed: String { L10n.string("paymentUpgradeFailed", table: "AppUI") }
    static var paymentUpgradePending: String { L10n.string("paymentUpgradePending", table: "AppUI") }
    static var paymentVerifyFootnoteCharge: String { L10n.string("paymentVerifyFootnoteCharge", table: "AppUI") }
    static var paymentVerifyFootnoteUpgrade: String { L10n.string("paymentVerifyFootnoteUpgrade", table: "AppUI") }
    static var paymentVerifySubtitle: String { L10n.string("paymentVerifySubtitle", table: "AppUI") }
    static var paymentVerifyTitle: String { L10n.string("paymentVerifyTitle", table: "AppUI") }
    static var permissionNeedAccessibility: String { L10n.string("permissionNeedAccessibility", table: "AppUI") }
    static var permissionNeedMic: String { L10n.string("permissionNeedMic", table: "AppUI") }
    static var permissionNeedScreen: String { L10n.string("permissionNeedScreen", table: "AppUI") }
    static var plan: String { L10n.string("plan", table: "AppUI") }
    static func planAccessibility(_ a0: String) -> String { L10n.string("planAccessibility", table: "AppUI", arguments: [a0]) }
    static func planEndsOn(_ a0: String) -> String { L10n.string("planEndsOn", table: "AppUI", arguments: [a0]) }
    static func planGiftEnds(_ a0: String) -> String { L10n.string("planGiftEnds", table: "AppUI", arguments: [a0]) }
    static var planGiftEndsUnknown: String { L10n.string("planGiftEndsUnknown", table: "AppUI") }
    static var planIntervalMonthly: String { L10n.string("planIntervalMonthly", table: "AppUI") }
    static var planIntervalYearly: String { L10n.string("planIntervalYearly", table: "AppUI") }
    static func planManualEnds(_ a0: String) -> String { L10n.string("planManualEnds", table: "AppUI", arguments: [a0]) }
    static var planManualEndsUnknown: String { L10n.string("planManualEndsUnknown", table: "AppUI") }
    static func planPausedUntilCharged(_ a0: String) -> String { L10n.string("planPausedUntilCharged", table: "AppUI", arguments: [a0]) }
    static var planPeriodEndUnknown: String { L10n.string("planPeriodEndUnknown", table: "AppUI") }
    static func plansCompareTo(_ a0: String, _ a1: String) -> String { L10n.string("plansCompareTo", table: "AppUI", arguments: [a0, a1]) }
    static var plansCurrent: String { L10n.string("plansCurrent", table: "AppUI") }
    static var plansCurrentPlan: String { L10n.string("plansCurrentPlan", table: "AppUI") }
    static func plansGet(_ a0: String) -> String { L10n.string("plansGet", table: "AppUI", arguments: [a0]) }
    static var plansMonthly: String { L10n.string("plansMonthly", table: "AppUI") }
    static var plansMonthlyCredits: String { L10n.string("plansMonthlyCredits", table: "AppUI") }
    static var planSourceUnknown: String { L10n.string("planSourceUnknown", table: "AppUI") }
    static var plansPerMonth: String { L10n.string("plansPerMonth", table: "AppUI") }
    static var plansPerYear: String { L10n.string("plansPerYear", table: "AppUI") }
    static var plansRedNote: String { L10n.string("plansRedNote", table: "AppUI") }
    static var plansUpgradeAwaitingVerification: String { L10n.string("plansUpgradeAwaitingVerification", table: "AppUI") }
    static func plansUpgradeTo(_ a0: String) -> String { L10n.string("plansUpgradeTo", table: "AppUI", arguments: [a0]) }
    static func plansYearEquivalent(_ a0: String) -> String { L10n.string("plansYearEquivalent", table: "AppUI", arguments: [a0]) }
    static func plansYearlySaves(_ a0: Int) -> String { L10n.string("plansYearlySaves", table: "AppUI", arguments: [a0]) }
    static var plansYearlyToggle: String { L10n.string("plansYearlyToggle", table: "AppUI") }
    static var planUnknown: String { L10n.string("planUnknown", table: "AppUI") }
    static var pluginCannotStartHint: String { L10n.string("pluginCannotStartHint", table: "AppUI") }
    static var pluginNeedsAttention: String { L10n.string("pluginNeedsAttention", table: "AppUI") }
    static var pluginNotRunningHint: String { L10n.string("pluginNotRunningHint", table: "AppUI") }
    static func pluginNotRunningTitle(_ a0: String) -> String { L10n.string("pluginNotRunningTitle", table: "AppUI", arguments: [a0]) }
    static var pluginPageFailed: String { L10n.string("pluginPageFailed", table: "AppUI") }
    static var pluginStart: String { L10n.string("pluginStart", table: "AppUI") }
    static var pluginUnavailable: String { L10n.string("pluginUnavailable", table: "AppUI") }
    static var pluginsAgentBody: String { L10n.string("pluginsAgentBody", table: "AppUI") }
    static var pluginsAgentTitle: String { L10n.string("pluginsAgentTitle", table: "AppUI") }
    static func pluginsBadge(_ a0: String) -> String { L10n.string("pluginsBadge", table: "AppUI", arguments: [a0]) }
    static func pluginsSwitchOffInVoiceSettings(_ a0: String) -> String { L10n.string("pluginsSwitchOffInVoiceSettings", table: "AppUI", arguments: [a0]) }
    static var pluginsChipInFront: String { L10n.string("pluginsChipInFront", table: "AppUI") }
    static var pluginsChipMic: String { L10n.string("pluginsChipMic", table: "AppUI") }
    static var pluginsColumnCPU: String { L10n.string("pluginsColumnCPU", table: "AppUI") }
    static var pluginsColumnMemory: String { L10n.string("pluginsColumnMemory", table: "AppUI") }
    static var pluginsColumnOn: String { L10n.string("pluginsColumnOn", table: "AppUI") }
    static var pluginsColumnPlugin: String { L10n.string("pluginsColumnPlugin", table: "AppUI") }
    static var pluginsColumnUptime: String { L10n.string("pluginsColumnUptime", table: "AppUI") }
    static var pluginsDeviceNotConnected: String { L10n.string("pluginsDeviceNotConnected", table: "AppUI") }
    /// Caption line for the name screen (the full-screen image the host draws when the selected plugin has no on-screen display).
    static var pluginsNameCardCaption: String { L10n.string("pluginsNameCardCaption", table: "AppUI") }
    static func pluginsDeviceScreenLine(_ a0: String) -> String { L10n.string("pluginsDeviceScreenLine", table: "AppUI", arguments: [a0]) }
    static var pluginsEmptyBody: String { L10n.string("pluginsEmptyBody", table: "AppUI") }
    static var pluginsEmptyTitle: String { L10n.string("pluginsEmptyTitle", table: "AppUI") }
    static var pluginsExportEllipsis: String { L10n.string("pluginsExportEllipsis", table: "AppUI") }
    static var pluginsGroup: String { L10n.string("pluginsGroup", table: "AppUI") }
    static var pluginsLogSubtitle: String { L10n.string("pluginsLogSubtitle", table: "AppUI") }
    static func pluginsLogTitle(_ a0: String) -> String { L10n.string("pluginsLogTitle", table: "AppUI", arguments: [a0]) }
    static var pluginsMetricNotMeasured: String { L10n.string("pluginsMetricNotMeasured", table: "AppUI") }
    static func pluginsMicLine(_ a0: String) -> String { L10n.string("pluginsMicLine", table: "AppUI", arguments: [a0]) }
    static var pluginsMore: String { L10n.string("pluginsMore", table: "AppUI") }
    static var pluginsNoSettings: String { L10n.string("pluginsNoSettings", table: "AppUI") }
    static var pluginsOnDevice: String { L10n.string("pluginsOnDevice", table: "AppUI") }
    static var pluginsOnYourDevice: String { L10n.string("pluginsOnYourDevice", table: "AppUI") }
    static var pluginsOpenFolder: String { L10n.string("pluginsOpenFolder", table: "AppUI") }
    static var pluginsOpenPage: String { L10n.string("pluginsOpenPage", table: "AppUI") }
    static var pluginsPreviewLast: String { L10n.string("pluginsPreviewLast", table: "AppUI") }
    static var pluginsPreviewLive: String { L10n.string("pluginsPreviewLive", table: "AppUI") }
    static var pluginsPreviewNone: String { L10n.string("pluginsPreviewNone", table: "AppUI") }
    static var pluginsScanFailedTitle: String { L10n.string("pluginsScanFailedTitle", table: "AppUI") }
    static var pluginsStatRestarts: String { L10n.string("pluginsStatRestarts", table: "AppUI") }
    static var pluginsStatusCantStart: String { L10n.string("pluginsStatusCantStart", table: "AppUI") }
    static var pluginsStatusConnecting: String { L10n.string("pluginsStatusConnecting", table: "AppUI") }
    static var pluginsStatusRestarting: String { L10n.string("pluginsStatusRestarting", table: "AppUI") }
    static func pluginsStatusRestartingIn(_ a0: String) -> String { L10n.string("pluginsStatusRestartingIn", table: "AppUI", arguments: [a0]) }
    static var pluginsStatusRunning: String { L10n.string("pluginsStatusRunning", table: "AppUI") }
    static var pluginsStatusStarting: String { L10n.string("pluginsStatusStarting", table: "AppUI") }
    static var pluginsStatusStopped: String { L10n.string("pluginsStatusStopped", table: "AppUI") }
    static var pluginsStatusOnDemand: String { L10n.string("pluginsStatusOnDemand", table: "AppUI") }
    static var pluginsKindSpeech: String { L10n.string("pluginsKindSpeech", table: "AppUI") }
    static var pluginsSpeechHotwords: String { L10n.string("pluginsSpeechHotwords", table: "AppUI") }
    static var pluginsSpeechOverview: String { L10n.string("pluginsSpeechOverview", table: "AppUI") }
    static var pluginsTabOutput: String { L10n.string("pluginsTabOutput", table: "AppUI") }
    static var pluginsTabOverview: String { L10n.string("pluginsTabOverview", table: "AppUI") }
    static var pluginsTabSettings: String { L10n.string("pluginsTabSettings", table: "AppUI") }
    static func pluginsTotal(_ a0: Int, _ a1: Int) -> String { L10n.string("pluginsTotal", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale)), a1.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static func pluginsTurnOn(_ a0: String) -> String { L10n.string("pluginsTurnOn", table: "AppUI", arguments: [a0]) }
    static var pluginsUninstallEllipsis: String { L10n.string("pluginsUninstallEllipsis", table: "AppUI") }
    static var pluginsViewFullLog: String { L10n.string("pluginsViewFullLog", table: "AppUI") }
    static var polishAndRewrite: String { L10n.string("polishAndRewrite", table: "AppUI") }
    static var press: String { L10n.string("press", table: "AppUI") }
    static func priceMonthly(_ a0: String) -> String { L10n.string("priceMonthly", table: "AppUI", arguments: [a0]) }
    static func pricePlusTax(_ a0: String) -> String { L10n.string("pricePlusTax", table: "AppUI", arguments: [a0]) }
    static func priceYearly(_ a0: String) -> String { L10n.string("priceYearly", table: "AppUI", arguments: [a0]) }
    static var privacyGroup: String { L10n.string("privacyGroup", table: "AppUI") }
    static var privacyPolicy: String { L10n.string("privacyPolicy", table: "AppUI") }
    static func receiptFirst(_ a0: String) -> String { L10n.string("receiptFirst", table: "AppUI", arguments: [a0]) }
    static var receiptFirstNoPlan: String { L10n.string("receiptFirstNoPlan", table: "AppUI") }
    static var receiptOther: String { L10n.string("receiptOther", table: "AppUI") }
    static var receiptPending: String { L10n.string("receiptPending", table: "AppUI") }
    static func receiptRenewal(_ a0: String) -> String { L10n.string("receiptRenewal", table: "AppUI", arguments: [a0]) }
    static var receiptRenewalNoPlan: String { L10n.string("receiptRenewalNoPlan", table: "AppUI") }
    static var receipts: String { L10n.string("receipts", table: "AppUI") }
    static var receiptsLoadMore: String { L10n.string("receiptsLoadMore", table: "AppUI") }
    static var receiptsOlder: String { L10n.string("receiptsOlder", table: "AppUI") }
    static var receiptStatusUnknown: String { L10n.string("receiptStatusUnknown", table: "AppUI") }
    static var receiptUnpaid: String { L10n.string("receiptUnpaid", table: "AppUI") }
    static func receiptUpgrade(_ a0: String) -> String { L10n.string("receiptUpgrade", table: "AppUI", arguments: [a0]) }
    static var receiptUpgradeNoPlan: String { L10n.string("receiptUpgradeNoPlan", table: "AppUI") }
    static var receiptVoid: String { L10n.string("receiptVoid", table: "AppUI") }
    static var recordsEmptyBody: String { L10n.string("recordsEmptyBody", table: "AppUI") }
    static var recordsEmptyTitle: String { L10n.string("recordsEmptyTitle", table: "AppUI") }
    static var recordsRetention: String { L10n.string("recordsRetention", table: "AppUI") }
    static var recordsRetentionHint: String { L10n.string("recordsRetentionHint", table: "AppUI") }
    static var remove: String { L10n.string("remove", table: "AppUI") }
    static func removedLearnedWords(_ a0: String) -> String { L10n.string("removedLearnedWords", table: "AppUI", arguments: [a0]) }
    static var renewalChangeNotShownYet: String { L10n.string("renewalChangeNotShownYet", table: "AppUI") }
    static var renewalUpdating: String { L10n.string("renewalUpdating", table: "AppUI") }
    static func renews(_ a0: String, _ a1: String) -> String { L10n.string("renews", table: "AppUI", arguments: [a0, a1]) }
    static func renewsOn(_ a0: String) -> String { L10n.string("renewsOn", table: "AppUI", arguments: [a0]) }
    static func renewsYearly(_ a0: String, _ a1: String) -> String { L10n.string("renewsYearly", table: "AppUI", arguments: [a0, a1]) }
    static var repairButton: String { L10n.string("repairButton", table: "AppUI") }
    static var repairTitle: String { L10n.string("repairTitle", table: "AppUI") }
    static var replace: String { L10n.string("replace", table: "AppUI") }
    static func resets(_ a0: String) -> String { L10n.string("resets", table: "AppUI", arguments: [a0]) }
    static var restart: String { L10n.string("restart", table: "AppUI") }
    static var restoreDefaultSettings: String { L10n.string("restoreDefaultSettings", table: "AppUI") }
    static var resumeRenewal: String { L10n.string("resumeRenewal", table: "AppUI") }
    static func retentionDays(_ a0: Int) -> String { L10n.string("retentionDays", table: "AppUI", arguments: [a0.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static var retentionForever: String { L10n.string("retentionForever", table: "AppUI") }
    static var retry: String { L10n.string("retry", table: "AppUI") }
    static func samplePreviewAccessibility(_ a0: String) -> String { L10n.string("samplePreviewAccessibility", table: "AppUI", arguments: [a0]) }
    static var sampleSessionLogin: String { L10n.string("sampleSessionLogin", table: "AppUI") }
    static var sampleSessionMigration: String { L10n.string("sampleSessionMigration", table: "AppUI") }
    static var sampleSessionReadme: String { L10n.string("sampleSessionReadme", table: "AppUI") }
    static var sampleSessionReport: String { L10n.string("sampleSessionReport", table: "AppUI") }
    static var sampleSessionSettings: String { L10n.string("sampleSessionSettings", table: "AppUI") }
    static var searchRecordsPlaceholder: String { L10n.string("searchRecordsPlaceholder", table: "AppUI") }
    static var searchWordsOrPhrases: String { L10n.string("searchWordsOrPhrases", table: "AppUI") }
    static var sentenceSeparator: String { L10n.string("sentenceSeparator", table: "AppUI") }
    static var sessionOrdering: String { L10n.string("sessionOrdering", table: "AppUI") }
    static var sessionOrderingHint: String { L10n.string("sessionOrderingHint", table: "AppUI") }
    static var settingNotSet: String { L10n.string("settingNotSet", table: "AppUI") }
    static var settingSecretHide: String { L10n.string("settingSecretHide", table: "AppUI") }
    static var settingSecretReveal: String { L10n.string("settingSecretReveal", table: "AppUI") }
    static var signInModelAccount: String { L10n.string("signInModelAccount", table: "AppUI") }
    static var signOut: String { L10n.string("signOut", table: "AppUI") }
    static var signOutEllipsis: String { L10n.string("signOutEllipsis", table: "AppUI") }
    static var signIn: String { L10n.string("signIn", table: "AppUI") }
    static var signInTitle: String { L10n.string("signInTitle", table: "AppUI") }
    static var signInHint: String { L10n.string("signInHint", table: "AppUI") }
    static var signInAgain: String { L10n.string("signInAgain", table: "AppUI") }
    static var signInSessionExpired: String { L10n.string("signInSessionExpired", table: "AppUI") }
    static var signInWaitingTitle: String { L10n.string("signInWaitingTitle", table: "AppUI") }
    static var signInWaitingDetail: String { L10n.string("signInWaitingDetail", table: "AppUI") }
    static var signInReopen: String { L10n.string("signInReopen", table: "AppUI") }
    static var signInCopyLink: String { L10n.string("signInCopyLink", table: "AppUI") }
    static var signInRetry: String { L10n.string("signInRetry", table: "AppUI") }
    static var signInTimedOutTitle: String { L10n.string("signInTimedOutTitle", table: "AppUI") }
    static var signInTimedOutDetail: String { L10n.string("signInTimedOutDetail", table: "AppUI") }
    static var signInIncompleteTitle: String { L10n.string("signInIncompleteTitle", table: "AppUI") }
    static var signInIncompleteDetail: String { L10n.string("signInIncompleteDetail", table: "AppUI") }
    static var signInNetworkTitle: String { L10n.string("signInNetworkTitle", table: "AppUI") }
    static var signInNetworkDetail: String { L10n.string("signInNetworkDetail", table: "AppUI") }
    static var signInUnavailableTitle: String { L10n.string("signInUnavailableTitle", table: "AppUI") }
    static var signInUnavailableDetail: String { L10n.string("signInUnavailableDetail", table: "AppUI") }
    static var signInNoBrowserTitle: String { L10n.string("signInNoBrowserTitle", table: "AppUI") }
    static var signInNoBrowserDetail: String { L10n.string("signInNoBrowserDetail", table: "AppUI") }
    static var signInPortInUseTitle: String { L10n.string("signInPortInUseTitle", table: "AppUI") }
    static func signInPortInUseDetail(_ a0: String) -> String { L10n.string("signInPortInUseDetail", table: "AppUI", arguments: [a0]) }
    static var slashVibeCredits: String { L10n.string("slashVibeCredits", table: "AppUI") }
    static var speechToText: String { L10n.string("speechToText", table: "AppUI") }
    static var startupGroup: String { L10n.string("startupGroup", table: "AppUI") }
    static var topApps: String { L10n.string("topApps", table: "AppUI") }
    static var trialCreditsUsedUp: String { L10n.string("trialCreditsUsedUp", table: "AppUI") }
    static var tryAgain: String { L10n.string("tryAgain", table: "AppUI") }
    static var undo: String { L10n.string("undo", table: "AppUI") }
    static var update: String { L10n.string("update", table: "AppUI") }
    static var updateAvailable: String { L10n.string("updateAvailable", table: "AppUI") }
    static var updateNeedsDevice: String { L10n.string("updateNeedsDevice", table: "AppUI") }
    static var updates: String { L10n.string("updates", table: "AppUI") }
    static var upgrade: String { L10n.string("upgrade", table: "AppUI") }
    static var upgradeConfirm: String { L10n.string("upgradeConfirm", table: "AppUI") }
    static func upgradeCreditsByPlan(_ a0: String) -> String { L10n.string("upgradeCreditsByPlan", table: "AppUI", arguments: [a0]) }
    static var upgradeCreditsRow: String { L10n.string("upgradeCreditsRow", table: "AppUI") }
    static func upgradeCreditsValue(_ a0: String, _ a1: String) -> String { L10n.string("upgradeCreditsValue", table: "AppUI", arguments: [a0, a1]) }
    static var upgradeDifference: String { L10n.string("upgradeDifference", table: "AppUI") }
    static var upgradeDifferenceValue: String { L10n.string("upgradeDifferenceValue", table: "AppUI") }
    static var upgradeFootnote: String { L10n.string("upgradeFootnote", table: "AppUI") }
    static var upgradeFormTitle: String { L10n.string("upgradeFormTitle", table: "AppUI") }
    static var upgradeThenRow: String { L10n.string("upgradeThenRow", table: "AppUI") }
    static var usage: String { L10n.string("usage", table: "AppUI") }
    static func usedAgo(_ a0: String, _ a1: Int) -> String { L10n.string("usedAgo", table: "AppUI", arguments: [a0, a1.formatted(.number.locale(AppLocale.resolutionLocale))]) }
    static func usedBy(_ a0: String) -> String { L10n.string("usedBy", table: "AppUI", arguments: [a0]) }
    static var viewAll: String { L10n.string("viewAll", table: "AppUI") }
    static var viewPlans: String { L10n.string("viewPlans", table: "AppUI") }
    static var voiceAutoLearn: String { L10n.string("voiceAutoLearn", table: "AppUI") }
    static var voiceAutoLearnHint: String { L10n.string("voiceAutoLearnHint", table: "AppUI") }
    static func voicePermissionMissing(_ a0: String) -> String { L10n.string("voicePermissionMissing", table: "AppUI", arguments: [a0]) }
    static func voicePermissionOtherAllowed(_ a0: String) -> String { L10n.string("voicePermissionOtherAllowed", table: "AppUI", arguments: [a0]) }
    static func voicePermissionOthersAllowed(_ a0: String) -> String { L10n.string("voicePermissionOthersAllowed", table: "AppUI", arguments: [a0]) }
    static var voiceWritingGroup: String { L10n.string("voiceWritingGroup", table: "AppUI") }
    static var wordsUnit: String { L10n.string("wordsUnit", table: "AppUI") }
    static var yourProviderKeys: String { L10n.string("yourProviderKeys", table: "AppUI") }
}
