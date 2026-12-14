import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Edit the billing address: later renewals compute tax from this address.
/// The address holds no card data, so it uses the app's own fields and is saved to the backend
/// (docs/modules/Account/account-api.md "Purchase inside the App", row "Billing address update").
struct BillingAddressDialog: View {
    @ObservedObject var account: AccountCoordinator
    let onClose: () -> Void
    let onFinished: (String) -> Void

    private enum Field: Hashable { case country, line1, line2, city, state, postalCode }

    @State private var country = ""
    @State private var line1 = ""
    @State private var line2 = ""
    @State private var city = ""
    @State private var state = ""
    @State private var postalCode = ""
    @State private var busy = false
    @State private var actionError: String?
    @FocusState private var focus: Field?

    var body: some View {
        SVDialog(title: AppCopy.billingAddress, subtitle: AppCopy.billingAddressSubtitle, dismissOnScrim: !busy,
                 onClose: onClose) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                FormField(label: AppCopy.addressCountry, text: $country, field: .country, focus: $focus, night: true)
                FormField(label: AppCopy.addressLine1, text: $line1, field: .line1, focus: $focus, night: true)
                FormField(label: AppCopy.addressLine2, text: $line2, field: .line2, focus: $focus, night: true)
                HStack(alignment: .top, spacing: Theme.Spacing.md) {
                    FormField(label: AppCopy.addressCity, text: $city, field: .city, focus: $focus, night: true)
                    FormField(label: AppCopy.addressState, text: $state, field: .state, focus: $focus, night: true)
                    FormField(label: AppCopy.addressPostalCode, text: $postalCode, field: .postalCode, focus: $focus,
                              night: true, onSubmit: save)
                }
                if let actionError {
                    Text(actionError).font(Typography.caption()).foregroundStyle(Theme.Colors.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } footer: {
            SVOverlayButton(title: CreatorCopy.cancel, disabled: busy, action: onClose)
            SVOverlayButton(title: AppCopy.addressSave, kind: .primary, isBusy: busy, disabled: busy, action: save)
        }
        .onAppear(perform: fill)
    }

    private func fill() {
        guard case .known(let address) = account.snapshot.summary.value?.billingAddress else { return }
        country = address.country ?? ""
        line1 = address.line1 ?? ""
        line2 = address.line2 ?? ""
        city = address.city ?? ""
        state = address.state ?? ""
        postalCode = address.postalCode ?? ""
    }

    private func save() {
        guard !busy else { return }
        let code = country.trimmingCharacters(in: .whitespaces).uppercased()
        // Stripe addresses accept only two-letter country codes; the other fields vary by country and are validated
        // by the backend and Stripe.
        guard code.count == 2, code.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            actionError = AppCopy.addressCountryInvalid
            focus = .country
            return
        }
        func value(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let address = AccountSummary.BillingAddress(line1: value(line1), line2: value(line2), city: value(city),
                                                    state: value(state), postalCode: value(postalCode), country: code)
        busy = true
        actionError = nil
        Task {
            defer { busy = false }
            do throws(AccountClientError) {
                try await account.updateBillingAddress(address)
                onFinished(AppCopy.addressSaved)
            } catch {
                actionError = AccountActionError.message(error)
            }
        }
    }
}
