---
kind: reference
---

# Plans, credits and payments

The Mac displays the server's account decisions. The admin service calculates entitlements and credits. The app reads them through the backend and never contacts the admin service directly.

A purchase can finish before the updated plan reaches the Mac. Use the account summary to confirm access. For a specific field, go to [endpoints](#endpoints). For a missing purchase capability, see [backend requirements](#purchase-inside-the-app).

## Account behavior

The plan summary, catalog and invoices load independently. Missing data in one must not invent a balance or hide the others. [Authentication](../Auth/backend-auth.md) owns credentials and retry. Payment and speech both depend on server decisions.

- For interrupted purchases see [purchase inside the App](#purchase-inside-the-app).
- For exhausted credits see [speech quota gate](#speech-quota-gate).
- Offline previews and tests can select sample data explicitly with `account.preview.useFake` in Debug only. Release never substitutes it for a failed request.

### Entitlements

Read capabilities and limits from the returned entitlements. Never infer access from a plan name. A missing key, unreadable summary or wrong type leaves the value unknown. Neither disabled nor zero is a safe substitute.

Settings lists features and limits under their localized labels or raw keys. A missing value reads as unavailable. When `pro_dictation_free` is true, Settings and the status menu highlight credit-free dictation. The reserved credits do not limit dictation.

The summary separates monthly `planRemaining` from long-lived `extraRemaining`. Only monthly credits reset at `nextResetAt`. Bars and the sidebar ring show `planRemaining / total` when the monthly total is positive. The combined `remaining` can exceed `total`. Both balances are required, including explicit zeroes.

### Speech quota gate

The [speech service](../VoiceInput/speech-websocket-protocol.md#errors-and-timeouts) decides admission. On `QUOTA_EXHAUSTED` the capsule reports the rejection and the App refreshes the summary. The sidebar warns when the server reports `exhausted`, except for credit-free dictation. A pending reservation suppresses further purchase offers. A paid account sees the reset time and an upgrade only when the summary offers one.

## Buying or changing a plan

First identify the choices the user is allowed to make. A checkout, an upgrade and a failed renewal each require different evidence before the app can report success.

### Catalog

The catalog describes offers for sale. The active monthly allowance, dictation switch and limits come from the summary even if the tier has changed or disappeared from the catalog. Each keyed comparison uses that snapshot. The credit bars compare monthly allowances when every metered offer supplies one. Credit-free offers show their dictation benefit in place of a bar. When only yearly prices exist, the dialog selects yearly.

The App refreshes the summary before opening a payment flow. A change in the kind of purchase or gift deadline stops the flow for another selection.

### Manual gifts and reservations

With `plan.source == manual`, no subscription and a known end date, every paid offer can be reserved, including the same tier or Lite during Pro. A device gift (`gift`) keeps its checkout rules. Without a reservation a manual gift expires naturally without a charge.

1. A missing billing address opens the existing address editor. Saving creates the customer if necessary and asks the server to validate the tax location. An unreadable address blocks authorization until it can be checked. Stripe automatic tax requires a valid customer location.
2. Gift setup authorizes a card for later use. Only after Stripe.js completes setup does the App confirm that SetupIntent through the gift endpoint. Ordinary card replacement can retry invoices immediately and must never handle this authorization. Report a reservation as scheduled only when the confirmation says `scheduled` and matches both the selected SKU and the agreed start time. For any other returned reservation, keep the form locked and direct the user to Billing.
3. The gift keeps its original tier and deadline. The first successful charge at expiry grants paid access through the server. Only the summary changes the active benefits.
4. A non-null `giftPurchase` blocks a second purchase. Billing shows the selected SKU or matching offer, its current catalog price before tax when known, and the first charge time. The API supplies no reserved amount. A `scheduled` reservation or an `unknown` creation result can be cancelled before that time. Cancellation preserves the gift. At `payment_pending`, refresh to check the first charge. An uncertain response triggers a read without resubmitting the write.

### Checkout and activation

After the form reports completion the App checks the checkout result, then re-reads the summary every 2 seconds for up to 30 seconds until a paid subscription appears. On timeout it says payment was received and the plan is taking longer to activate, and never claims success. When the checkout result cannot be read, or the backend does not report the session `complete`, the result is unknown ([Errors and refresh](#errors-and-refresh)): the App never says payment was received. In every case the form stays locked once Stripe has confirmed the payment, so the page never takes a second payment. The backend's Stripe webhook grants the entitlements.

### Upgrade

Only `subscription.upgradeOptions` authorizes an upgrade. A failed renewal blocks purchase. For `pendingUpgrade`, choose the same SKU again to continue bank verification. A different choice may return `UPGRADE_PENDING`.

The confirmation page shows the saved card and the new list price. Confirm sends the displayed `sku`, integer `unitAmount` and lowercase `currency`. On `PRICE_CHANGED`, refresh both catalog and summary and require another explicit confirmation. The list price excludes tax and proration. The page explains the immediate charge and new renewal cycle without estimating the difference ([Backend rules](#backend-rules)).

### Change card and failed renewals

A subscription in `past_due` / `unpaid` is suspended for non-payment: its paid entitlements end that day. "Renewal failed" depends only on the subscription status; "back on Free" is said only when `plan.key == "free"`. When a gift period or a support extension also applies, the tier stays (`plan.source` is `gift` / `manual`) and the App says that tier is currently provided by it (`AccountSummary.renewalFailure`).

Billing's notice offers "Retry" as the primary action and "Change card" beside it (a full-window page; saving lets `confirm` charge at once); the plans dialog offers only "Change card". Changing the card is always available from the payment-method row and charges nothing that day (`AccountCardUpdate`). `confirm` and retry return every past-due invoice the backend retried, each `paid`, `failed`, `requires_action` with a client secret, or `unknown` (the backend could not tell whether it charged, or another retry holds the invoice). The App reads them into a closed set (`AccountRetriedInvoice.Status`; `requires_action` without a secret is unknown, any other status a malformed response) and decides what follows (`AccountInvoiceRetryOutcome`):

- One needs bank verification: the verification form opens for the first such invoice. Once the bank verifies it, the coordinator re-reads the summary every 2 seconds for up to 30 seconds and reports success only when the subscription is no longer `past_due` / `unpaid`; a summary still past due when the wait runs out may only be late, so that result, like an unreadable summary, is unknown. The receipts never decide this. When the retry also left another invoice declined or awaiting verification, this one verification cannot settle the bill, so the App says it is still unpaid without waiting. The dialog cannot be closed while it waits.
- None needs verification and all were paid: the same wait applies, because the summary follows the webhook a few seconds behind the charge. Success is reported only once the subscription is no longer `past_due` / `unpaid`, so Billing has already dropped the failed-renewal notice when the success message appears; a wait that runs out is unknown. The card page stays locked while it waits, and so do Billing's buttons after "Retry".
- None needs verification but one is `unknown`: the result is not known yet, check Billing later — never a decline.
- None needs verification and one was declined: the card changed (or the retry ran) but the past-due invoice is still unpaid.

Whether the account is past due is `renewalFailure` alone, never the receipts: an open invoice left by a subscription that was cancelled after failed retries stays in the receipts but is never charged again. The card page after a failed renewal therefore names the paused plan and says that saving charges the failed renewal again; it shows no amount, because which invoices the backend charges is its rule and it sends no total ([Backend rules](#backend-rules)).

### Receipts and billing address

A receipt row is "date · description · amount · download". The description is built from `billingReason` and `planKey`; the status reads unpaid, void, pending or unknown, never Stripe's raw code; the amount is what was paid, or what is due (tax included) when unpaid. An invoice with an empty PDF has no download. Under the payment method sits "Billing address · Edit"; an unreadable address says "unavailable", not "none". For reservations see [manual gifts](#manual-gifts-and-reservations).

## Errors and refresh

- **Unknown is not a value.** When the summary fails (503 `ACCOUNT_UNAVAILABLE`, offline, signed out) the credits read "unavailable", "offline" or "sign in to view", the plan badge is not drawn and Upgrade is hidden; never 0 or Free. A failed refresh drops the previous data instead of showing it; a refresh cancelled because the screen that started it closed is not a failure and leaves what was shown.
- **401** is retried once by `AuthenticatedURLSession` after a token refresh; a second 401 shows "sign in to view".
- **Stale catalog or subscription.** A payment action that returns `ALREADY_SUBSCRIBED`, `SKU_UNAVAILABLE`, `UPGRADE_PENDING`, `SUBSCRIPTION_PAST_DUE`, `UPGRADE_NOT_ALLOWED`, `SKU_NOT_FOUND`, `PRICE_CHANGED`, `GIFT_SETUP_INCOMPLETE`, `GIFT_RESERVATION_CONFLICT` or `INVALID_REQUEST` makes `AccountCoordinator` re-read the summary and catalog before the error reaches the UI.
- **Result unknown.** A 5xx, a transport failure, or a 2xx whose body cannot be read from `upgrade`, `confirm` or retry is `resultUnknown`, and so is any failure to read the checkout result after the form completes, or a session the backend does not report `complete`: the coordinator re-reads the summary and invoices and the UI says the result is not known yet, check Billing later — neither success nor failure. 503 `ACCOUNT_UNAVAILABLE` from `upgrade`, `confirm` or retry is still a definite failure, and so is a 5xx from `checkout`, which only creates a session. A response from them that lacks the publishable key is a definite failure too (`paymentFormUnavailable`), after which the summary is re-read.
- **Cancel and resume** read only the status code. The summary, the state shown, follows the backend's webhook a few seconds later, so the coordinator re-reads it every 2 seconds for up to 30 seconds until it shows the change, with the buttons locked and the page saying it is updating; when the wait runs out the page says the change is made but not shown yet.
- **When to refresh:** after sign-in, after each voice usage record is stored (2-second debounce), when the plans dialog or Settings opens, and on `QUOTA_EXHAUSTED`, the device tutorial included. Signing out clears all account data.

## Endpoints

| Endpoint | Used for |
|---|---|
| `GET /app/v1/account/summary` | Sidebar credits ring, status panel, Settings › Account / Billing, "current" and upgrade options in the plans dialog |
| `GET /app/v1/account/catalog` | Prices and selling points in the plans dialog and Billing (configured in the admin console, English only) |
| `POST /app/v1/account/checkout` `{sku}` | First purchase; returns `uiMode`, `sessionId`, `clientSecret`, `publishableKey` |
| `GET /app/v1/account/checkout/{sessionId}` | Checks `status` after the form completes |
| `POST /app/v1/account/subscription/{cancel,resume,upgrade}` | Cancel at period end, resume, upgrade (a form comes back with `requires_action`) |
| `POST /app/v1/account/gift-purchase/setup` | `{sku}` returns `{setupIntentId, clientSecret, publishableKey}` |
| `POST /app/v1/account/gift-purchase/confirm` | `{setupIntentId}` returns `{sku, startsAt, status}` as in summary `giftPurchase` |
| `POST /app/v1/account/gift-purchase/cancel` | Empty object returns `{cancelled: true}` |
| `POST /app/v1/account/payment-method/{setup,confirm}` | Change card; `confirm` returns the past-due invoices the backend retried |
| `GET /app/v1/account/invoices?limit=20&startingAfter=<id>` | Billing's receipts; with `hasMore`, "Load more" pages from the id of the last loaded invoice |
| `POST /app/v1/account/invoices/retry` | "Retry" after a failed renewal: charge the current card again |
| `POST /app/v1/account/billing-address` | Edit the billing address |

The summary carries no Stripe publishable key; only responses that open a form do.

### Conventions and optional fields

Fields are lowerCamelCase; amounts are integers in the currency's minor unit with a lowercase currency code; times are Unix seconds; an absent value is `null`; an error body is `{code, message}`.

| Field | In the App | When absent or `null` |
|---|---|---|
| summary `plan.key`, `credits.*`, `subscription.status`, `upgradeOptions`, `pendingUpgrade`, `cancelAtPeriodEnd` | Required | The whole summary is a malformed response: "account information not recognized" |
| summary `plan.name` | Optional | "Unknown plan" |
| summary `plan.source` | Optional | No source note |
| summary `subscription.sku`, `interval`, `currentPeriodStart`, `currentPeriodEnd` | Optional | The renewal line says the date is unavailable; no price |
| summary `subscription.paymentMethod`, `paymentMethodStatus` | Optional | Read into one of known card, no card, unavailable (`AccountSummary.PaymentMethodState`). Status `none`, or no status and no card, is no card; status `unknown`, `ok` without a card, or a card that does not decode is unavailable, never no card |
| summary `features`, `limits` | Optional, read by key | Collected into `AccountEntitlements`: only booleans and integers; unknown keys are kept and listed under their raw name ([Entitlements](#entitlements)), a value of the wrong type drops only that entry |
| checkout / setup `publishableKey` | Required | `paymentFormUnavailable`: "payment is unavailable right now", distinct from a malformed response. A backend with no key configured answers 503 `ACCOUNT_UNAVAILABLE` instead |
| upgrade `requires_action` `publishableKey` | Required | As for checkout |
| confirm `retriedInvoices` | Required | Malformed response, never "no past-due invoices" |
| invoices `hasMore` | Required | Malformed response |

### Purchase inside the App

Payment happens inside the app. The client supports the following additions. Backend support is incomplete, so each missing field has an explicit outcome. The backend contract governs disagreements about these fields. Prices exclude tax, and tax is added at checkout from the billing address (Stripe Tax).

| Item | Endpoint or field | Content | When missing, the App |
|---|---|---|---|
| Checkout Elements | Checkout session as Checkout Elements | `ui_mode: "elements"` on the same Stripe API version as the `js.stripe.com` build the App loads, automatic tax, required billing address, card only, the existing customer. Response adds `uiMode: "elements"`; a required `return_url` is `https://app.slashvibe.ai/account-form/return` and is never followed for cards | `uiMode` other than `elements`: `paymentFormUnavailable`; the old embedded checkout is not loaded |
| Invoice retry | `POST /app/v1/account/invoices/retry` | Retries the past-due invoices on the default card ([Backend rules](#backend-rules)); `{retriedInvoices, publishableKey}`, the key present at least when one needs verification; 409 `NO_OPEN_INVOICE` when there is none | Other errors say the retry is unavailable, never success |
| Billing address in the summary | summary `billingAddress`, `billingAddressStatus` | `{line1, line2, city, state, postalCode, country}` or `null`; status `ok` / `none` / `unknown` | Treated as `unknown`; "Edit" stays available |
| Billing address update | `POST /app/v1/account/billing-address` | Body as `billingAddress`, answers `{billingAddress}`; 400 `INVALID_REQUEST` for an invalid address | Server error shown, address unchanged |
| Plan end date | summary `plan.expiresAt` | End of a gift period or support extension; `null` for paid and Free | "End date unavailable"; no default |
| Invoice plan | invoice `planKey` | The plan the invoice charged, or `null` | Description without the plan name |
| Tier credits and row keys | catalog plan `credits`, highlight `key` | Monthly credits per tier (Free included); a stable row key shared across tiers, equal to the entitlement key when the row is one | No credits bars; no "Current: …" comparison |
| Payment action timeout | `upgrade`, `confirm`, invoice retry | The client allows 30 seconds for writes, beyond the server’s 25-second paid write wait; a timeout answers 504 `ACCOUNT_RESULT_UNKNOWN` | 5xx from `upgrade`, `confirm`, retry is "result unknown" ([Errors and refresh](#errors-and-refresh)) |

### Backend rules

What the App relies on beyond the contract, checked against the backend's code and the Stripe sandbox (2026-12-10):

| Rule | Status | What the App does |
|---|---|---|
| An upgrade invoices at once (`proration_behavior=always_invoice`) and restarts the billing cycle that day (`billing_cycle_anchor=now`): the next renewal is one period after the upgrade, and the charge is the new plan's full price minus the unused part of the current plan | Confirmed | The upgrade page states the proration rule and shows no renewal date |
| `confirm` and retry charge only open invoices of the current, serving subscription that Stripe has already tried to collect, upgrade invoices excluded; `uncollectible` invoices and those of a cancelled subscription are never charged again | Confirmed | Past due is read from `renewalFailure`, not from the receipts |
| The total past due, or the list of invoices a retry would charge (in the summary or the card setup response) | Not provided; requested from the backend | The card page shows no amount |
| A preview of the prorated upgrade charge (`GET /app/v1/account/subscription/upgrade-preview?sku=`, reserved) | Not provided | The upgrade page states the proration rule instead of an amount |
| The SKU of an upgrade waiting for verification (summary `subscription.pendingUpgradeSku`) | Not provided; requested from the backend | The plans dialog asks the user to choose the same plan and billing period again |

## Stripe form

`AccountStripeFormView` loads the bundled `Resources/Account/AccountStripeForm.html` in a `WKWebView`, rendered by Stripe.js on the same API version the backend uses ("Checkout Elements" under [Purchase inside the App](#purchase-inside-the-app)). First purchase, gift authorization and card change are the full-window `AccountCheckoutPage`: the App draws the amount summary on the left (dark in both appearances), the Stripe form sits on white on the right, styled with the Appearance API, card payments only. The skeleton, `AccountPaymentPageLayout`, is shared with the upgrade page. The web page fills the whole right column and places the form by `inset`, so the form scrolls from anywhere in the column. The page draws no scroll bar; while more of the form lies below, its bottom edge fades to the page's white over `Theme.Layout.scrollEdgeFade`, passed in by `AccountStripeFormView`, and the fade follows the form as Stripe's fields grow.

The original request determines the Stripe mode and form. A price, tax or language update cannot change what the user authorizes. While a confirmation is in progress or its outcome is pending, ignore repeated completion and late form messages so they cannot trigger a second write or reopen the form.

| Mode | Used for | Stripe.js |
|---|---|---|
| `checkout` | First purchase | Checkout Elements with Payment and Billing Address Elements, `confirm({redirect: "if_required"})`; the session's `change` event sends subtotal, tax and total to the summary column (tax reads "calculated from billing address" while the address is pending; without automatic tax the total shows directly). A tax amount of zero is labeled without a name or rate, because Stripe returns both even where it collects nothing, and the session does not say why |
| `setup` | Change card or authorize a reservation | Payment Element and `confirmSetup({redirect: "if_required"})` |
| `action` | Bank verification for an upgrade or retried charge (dialog) | `handleNextAction` |

- The Stripe sandbox adds a test-assistant badge in the bottom-right corner (production has none); `developerTools.assistant.enabled: false` at initialization turns it off so sandbox acceptance matches production. Card brand icons and Link (one-click checkout) inside the form are rendered by Stripe; whether Link appears is set in the payment-method configuration the backend uses to create the session, not in the App.
- Errors the user can fix (declined card, incomplete address) show in the form and keep the page open; only a form that fails to load reports a payment form error.
- Card numbers are typed only into Stripe's iframe and never pass through the page, the App or the backend. `clientSecret` reaches the page only through a JavaScript call; it is never stored or logged.
- The page loads with `https://app.slashvibe.ai/account-form/` as its document origin (the `baseURL` of `loadHTMLString`) and sends no request to it; postMessage between Stripe.js and its iframes needs a non-empty origin.
- The main frame may navigate only to the page itself and `stripe.com` / `stripe.network` / `stripecdn.com`; subframes may load any https page (3-D Secure pages are hosted by the card issuer). Other links open in the default browser. Website data uses a non-persistent store.
- The App accepts form messages only from the main frame; a message from a subframe is dropped and logged.
