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
    private let account: AccountStore
    private var cancellables = Set<AnyCancellable>()
    private var refreshTask: Task<Void, Never>?

    convenience init(account: AccountStore, credentials: BrowserSignInStore, recording: RecordingStore) {
        // The credential store has already changed when the presentation notifies.
        // Reading on a later turn can collapse a sign-out and sign-in into two signed-in events.
        let signInChanges = credentials.objectWillChange
            .compactMap { [weak credentials] _ -> Bool? in
                guard let state = credentials?.credentialState, state != .unavailable else { return nil }
                return state == .present
            }
            .eraseToAnyPublisher()
        self.init(account: account, signInChanges: signInChanges,
                  usageDidPersist: recording.usageDidPersistPublisher, quotaRefusals: recording.quotaRefusalPublisher)
    }

    /// The stream may repeat a value. Only a change starts or ends a session.
    init(account: AccountStore, signInChanges: AnyPublisher<Bool, Never>,
         usageDidPersist: AnyPublisher<Void, Never>, quotaRefusals: AnyPublisher<Void, Never>) {
        self.account = account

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

        refresh()
    }

    deinit { refreshTask?.cancel() }

    private func loginChanged(_ isLoggedIn: Bool) {
        guard isLoggedIn != account.signedIn else { return }
        refreshTask?.cancel()
        account.setSignedIn(isLoggedIn)
        refresh()
    }

    private func refresh() {
        guard account.signedIn else { return }
        refreshTask?.cancel()
        refreshTask = Task { [account] in await account.refreshSummary() }
    }
}
