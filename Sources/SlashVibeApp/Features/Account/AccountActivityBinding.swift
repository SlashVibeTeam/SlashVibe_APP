import Combine
import Foundation
import SlashVibeApplication
import SlashVibeDomain

/// Refreshes account data on user activity: a sign-in state change, a stored voice usage record, or voice blocked
/// by the quota gate (docs/modules/Account/account-api.md "Errors and refresh").
/// Running out of quota posts no notification: the refreshed summary shows the quota card at the bottom left of the
/// sidebar.
@MainActor
final class AccountActivityBinding {
    private let account: AccountCoordinator
    private var cancellables = Set<AnyCancellable>()
    private var signedIn: Bool

    convenience init(account: AccountCoordinator, credentials: BrowserSignInStore, recording: RecordingStore) {
        // objectWillChange fires before the value is assigned; read on the next run loop turn to get the new value.
        let signInChanges = credentials.objectWillChange
            .receive(on: RunLoop.main)
            .compactMap { [weak credentials] _ in credentials?.isLoggedIn }
            .eraseToAnyPublisher()
        self.init(account: account, signedIn: credentials.isLoggedIn, signInChanges: signInChanges,
                  usageDidPersist: recording.usageDidPersistPublisher, quotaRefusals: recording.quotaRefusalPublisher)
    }

    /// `signedIn` is the sign-in state now; `signInChanges` may repeat a value, only a change acts.
    init(account: AccountCoordinator, signedIn: Bool, signInChanges: AnyPublisher<Bool, Never>,
         usageDidPersist: AnyPublisher<Void, Never>, quotaRefusals: AnyPublisher<Void, Never>) {
        self.account = account
        self.signedIn = signedIn

        signInChanges
            .sink { [weak self] in self?.loginChanged($0) }
            .store(in: &cancellables)

        // One dictation may store usage several times; coalesce them into one refresh.
        usageDidPersist
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] in self?.refresh() }
            .store(in: &cancellables)

        quotaRefusals
            .sink { [weak self] in self?.refresh() }
            .store(in: &cancellables)

        if signedIn { refresh() } else { account.reset() }
    }

    private func loginChanged(_ isLoggedIn: Bool) {
        guard isLoggedIn != signedIn else { return }
        signedIn = isLoggedIn
        if isLoggedIn { refresh() } else { account.reset() }
    }

    private func refresh() {
        guard signedIn else { return }
        Task { await account.refreshSummary() }
    }
}
