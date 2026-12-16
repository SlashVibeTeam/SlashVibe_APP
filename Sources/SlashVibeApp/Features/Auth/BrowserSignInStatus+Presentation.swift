import SwiftUI

extension BrowserSignInStatus {
    /// Title and description of the sign-in process; `idle` has no process to describe.
    var copy: (title: String, detail: String)? {
        switch self {
        case .idle: nil
        case .waitingForBrowser: (AppCopy.signInWaitingTitle, AppCopy.signInWaitingDetail)
        case .browserUnavailable: (AppCopy.signInNoBrowserTitle, AppCopy.signInNoBrowserDetail)
        case .failed(.timedOut): (AppCopy.signInTimedOutTitle, AppCopy.signInTimedOutDetail)
        case .failed(.incomplete): (AppCopy.signInIncompleteTitle, AppCopy.signInIncompleteDetail)
        case .failed(.accountDisabled): (AppCopy.signInAccountDisabled, AppCopy.signInOtherAccount)
        case .failed(.accountNotAllowed): (AppCopy.signInAccountNotAllowed, AppCopy.signInOtherAccount)
        case .failed(.network): (AppCopy.signInNetworkTitle, AppCopy.signInNetworkDetail)
        case .failed(.serviceUnavailable): (AppCopy.signInUnavailableTitle, AppCopy.signInUnavailableDetail)
        case .failed(.callbackPortInUse(let port)):
            (AppCopy.signInPortInUseTitle, AppCopy.signInPortInUseDetail(String(port)))
        }
    }
}

extension BrowserSignInSnapshot {
    var sessionNotice: String {
        switch invalidationCode {
        case "AUTH_SIGNED_IN_ELSEWHERE": AppCopy.signInElsewhere
        case "AUTH_ACCOUNT_DISABLED": AppCopy.signInAccountDisabled
        case "AUTH_ACCOUNT_NOT_ALLOWED": AppCopy.signInAccountNotAllowed
        default: AppCopy.signInSessionExpired
        }
    }
}
