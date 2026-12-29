import Combine
import Foundation
import Testing
import SlashVibeApplication
import SlashVibeDomain
@testable import SlashVibeApp

/// Source: docs/modules/Account/account-api.md, "Errors and refresh" ("When to refresh") and "Speech quota gate".
@MainActor
@Suite
struct AccountActivityBindingTests {
    @Test
    func returningFromARefreshHasCurrentCreditsAndDoesNotRepublishAnUnchangedSummary() async {
        let client = StubAccountClient()
        let account = AccountStore(coordinator: AccountCoordinator(client: client), signedIn: true)
        await account.refreshSummary()
        #expect(account.snapshot.summary.value?.credits.remaining == 19)
        var changes = 0
        let token = account.objectWillChange.sink { changes += 1 }
        defer { token.cancel() }
        await account.refreshSummary()
        #expect(changes == 0)
        #expect(await client.summaryCalls == 2)
    }

    @Test
    func signingOutClearsCreditsImmediatelyAndReopeningCannotReplayTheOldCatalog() async throws {
        let client = StubAccountClient()
        let account = AccountStore(coordinator: AccountCoordinator(client: client), signedIn: true)
        let changes = PassthroughSubject<Bool, Never>()
        let binding = AccountActivityBinding(
            account: account, signInChanges: changes.eraseToAnyPublisher(),
            usageDidPersist: Empty().eraseToAnyPublisher(), quotaRefusals: Empty().eraseToAnyPublisher())
        defer { withExtendedLifetime(binding) {} }
        try #require(await eventuallyHolds { await account.snapshot.summary.value != nil })
        await client.holdNextReply()
        let oldPage = Task { await account.refreshCatalog() }
        try #require(await eventuallyHolds { await client.isWaiting })
        changes.send(false)
        #expect(account.snapshot == .signedOut)
        changes.send(true)
        changes.send(true)
        try #require(await eventuallyHolds { await account.snapshot.summary.value != nil })
        await client.releaseReply()
        await oldPage.value
        #expect(account.snapshot.catalog == .notLoaded)
        #expect(await client.summaryCalls == 2)
    }

    @Test("voice refused by the quota gate rereads the account summary")
    func quotaRefusalRereadsSummary() async throws {
        let client = StubAccountClient()
        let refusals = PassthroughSubject<Void, Never>()
        let binding = AccountActivityBinding(
            account: AccountStore(coordinator: AccountCoordinator(client: client), signedIn: true),
            signInChanges: Empty().eraseToAnyPublisher(), usageDidPersist: Empty().eraseToAnyPublisher(),
            quotaRefusals: refusals.eraseToAnyPublisher())
        try #require(await eventuallyHolds("signed in, the summary is read once") { await client.summaryCalls == 1 })

        refusals.send()
        await eventuallyHolds("the quota refusal reads the summary again") { await client.summaryCalls == 2 }
        withExtendedLifetime(binding) {}
    }
}
